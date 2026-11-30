import Foundation
import MPCore

// T43: per-channel level, delay and polarity ("alignment") stored with a profile.
//
// * Level: ±6 dB per channel, a balance trim on top of the fitted correction. Levels are relative: the preamp of
//   every channel is lowered by the largest positive level trim (`ChannelAlignment.headroomOffsetDB`), so a positive
//   trim never makes the loudest channel louder than the fitted correction (no extra clipping, no extra limiting) and
//   the left/right balance is exactly what the trims say. The applied gain per channel is
//   `appliedLevelDB(c) = levelDB(c) − headroomOffsetDB` (≤ 0).
// * Delay: 0–10 ms per channel (delay the nearer speaker so both arrive together). The engine rounds it to whole
//   samples at the running rate (≤ 10.4 µs error at 48 kHz, ≈ 3.6 mm of path).
// * Polarity: invert one channel.
//
// All three are neutral by default; a neutral alignment is an exact no-op in the engine and in every export, and is
// not written to the profile JSON (older profiles decode as `.none`). The left/right level match of the wizard's
// fit (T23) stays in the fitted per-channel preamps, because a retarget (T28) recomputes it; the level trims here
// are the user's own adjustment on top, so nothing is applied twice.

/// Level, delay and polarity of one output channel.
public struct ChannelTrim: Codable, Equatable, Sendable {
    /// Level trim, dB (clamped to `levelRange`).
    public var levelDB: Double { didSet { levelDB = Self.clamp(levelDB, Self.levelRange) } }
    /// Delay, milliseconds (clamped to `delayRange`).
    public var delayMS: Double { didSet { delayMS = Self.clamp(delayMS, Self.delayRange) } }
    /// Polarity inverted.
    public var inverted: Bool

    public static let levelRange: ClosedRange<Double> = -6...6
    public static let delayRange: ClosedRange<Double> = 0...10
    /// No change.
    public static let neutral = ChannelTrim()

    public init(levelDB: Double = 0, delayMS: Double = 0, inverted: Bool = false) {
        self.levelDB = Self.clamp(levelDB, Self.levelRange)
        self.delayMS = Self.clamp(delayMS, Self.delayRange)
        self.inverted = inverted
    }

    /// Changes nothing.
    public var isNeutral: Bool { levelDB == 0 && delayMS == 0 && !inverted }

    static func clamp(_ v: Double, _ r: ClosedRange<Double>) -> Double {
        guard v.isFinite else { return 0 }
        return min(max(v, r.lowerBound), r.upperBound)
    }

    private enum CodingKeys: String, CodingKey { case levelDB, delayMS, inverted }

    /// Lenient: missing values are neutral, out-of-range values are clamped.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(levelDB: try c.decodeIfPresent(Double.self, forKey: .levelDB) ?? 0,
                  delayMS: try c.decodeIfPresent(Double.self, forKey: .delayMS) ?? 0,
                  inverted: try c.decodeIfPresent(Bool.self, forKey: .inverted) ?? false)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if levelDB != 0 { try c.encode(levelDB, forKey: .levelDB) }
        if delayMS != 0 { try c.encode(delayMS, forKey: .delayMS) }
        if inverted { try c.encode(inverted, forKey: .inverted) }
    }
}

/// Per-channel alignment of a stereo profile (JSON key `alignment`; absent = `.none`).
public struct ChannelAlignment: Codable, Equatable, Sendable {
    public var left: ChannelTrim
    public var right: ChannelTrim

    /// Speed of sound used for the distance equivalents (m/s, ≈ 20 °C air; the same figure as MPMeasure).
    public static let speedOfSound = 343.0
    /// No alignment.
    public static let none = ChannelAlignment()

    public init(left: ChannelTrim = .neutral, right: ChannelTrim = .neutral) {
        self.left = left; self.right = right
    }

    private enum CodingKeys: String, CodingKey { case left, right }

    /// Lenient: a missing channel is neutral.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        left = try c.decodeIfPresent(ChannelTrim.self, forKey: .left) ?? .neutral
        right = try c.decodeIfPresent(ChannelTrim.self, forKey: .right) ?? .neutral
    }

    /// Writes only the channels that are not neutral.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if !left.isNeutral { try c.encode(left, forKey: .left) }
        if !right.isNeutral { try c.encode(right, forKey: .right) }
    }

    /// Both channels neutral: an exact no-op.
    public var isNeutral: Bool { left.isNeutral && right.isNeutral }

    public subscript(channel: AudioChannel) -> ChannelTrim {
        get { channel == .left ? left : right }
        set { if channel == .left { left = newValue } else { right = newValue } }
    }

    /// Every channel's preamp is lowered by this (dB, ≥ 0): the largest positive level trim.
    public var headroomOffsetDB: Double { max(0, left.levelDB, right.levelDB) }

    /// Broadband gain actually applied to `channel` on top of its EQ, dB (≤ 0): its level trim − `headroomOffsetDB`.
    /// Exactly 0 when no level trim is set.
    public func appliedLevelDB(_ channel: AudioChannel) -> Double {
        let off = headroomOffsetDB
        let lv = self[channel].levelDB
        return off == 0 ? lv : lv - off
    }

    /// Any level trim set.
    public var hasLevel: Bool { left.levelDB != 0 || right.levelDB != 0 }
    /// Any delay set.
    public var hasDelay: Bool { left.delayMS != 0 || right.delayMS != 0 }
    /// Any polarity inverted.
    public var hasPolarity: Bool { left.inverted || right.inverted }
    /// Largest channel delay, ms.
    public var maxDelayMS: Double { max(left.delayMS, right.delayMS) }

    /// Path length equivalent of a delay, centimetres.
    public static func centimetres(forDelayMS ms: Double) -> Double { ms / 1000 * speedOfSound * 100 }
    /// Delay equivalent of a path length, ms.
    public static func delayMS(forCentimetres cm: Double) -> Double { cm / 100 / speedOfSound * 1000 }

    /// Short description, e.g. "L −1.0 dB · R 0.42 ms, inverted"; "None" when neutral.
    public var summary: String {
        guard !isNeutral else { return "None" }
        return AudioChannel.allCases.compactMap { ch -> String? in
            let t = self[ch]
            guard !t.isNeutral else { return nil }
            var parts: [String] = []
            if t.levelDB != 0 { parts.append(String(format: "%+.1f dB", t.levelDB).replacingOccurrences(of: "-", with: "−")) }
            if t.delayMS != 0 { parts.append(String(format: "%.2f ms", t.delayMS)) }
            if t.inverted { parts.append("inverted") }
            return "\(ch == .left ? "L" : "R") " + parts.joined(separator: ", ")
        }.joined(separator: " · ")
    }
}

/// A suggested arrival-time alignment from per-speaker acoustic delays (wizard prefill, T43): delay the speaker whose
/// sound arrives first by the difference, so both arrive together at the measured position.
public struct ArrivalAlignment: Equatable, Sendable {
    /// The channel to delay (the nearer speaker).
    public var channel: AudioChannel
    /// Delay for `channel`, ms (clamped to `ChannelTrim.delayRange`).
    public var delayMS: Double
    /// Path-length difference, centimetres.
    public var distanceCM: Double { ChannelAlignment.centimetres(forDelayMS: delayMS) }
    /// The estimate can be trusted (both arrivals referenced to a loopback, plausible, not clamped).
    public var reliable: Bool
    /// Why the estimate is not reliable (nil when reliable).
    public var caveat: String?

    /// Smallest difference worth delaying, ms (below one sample at 48 kHz the engine would round it away).
    public static let minimumDelayMS = 0.02
    /// Longest plausible speaker → mic delay, ms (≈ 10 m).
    public static let maximumArrivalMS = 30.0

    public init(channel: AudioChannel, delayMS: Double, reliable: Bool, caveat: String? = nil) {
        self.channel = channel
        self.delayMS = ChannelTrim.clamp(delayMS, ChannelTrim.delayRange)
        self.reliable = reliable
        self.caveat = reliable ? nil : caveat
    }

    /// Button/toggle label, e.g. "Align arrival times: delay left by 0.42 ms (14 cm nearer)".
    public var label: String {
        String(format: "Align arrival times: delay %@ by %.2f ms (%.0f cm nearer)",
               channel == .left ? "left" : "right", delayMS, distanceCM)
    }

    /// The suggestion for two arrival times (speaker → mic, seconds; each referenced to the loopback). nil when either
    /// is missing or the difference is below `minimumDelayMS` (already aligned). `measurementsTrusted` = both
    /// measurements passed their quality checks; it is required for `reliable`, as are both arrivals being positive and
    /// below `maximumArrivalMS` and the difference fitting the 10 ms range.
    public static func suggest(leftArrivalSeconds l: Double?, rightArrivalSeconds r: Double?,
                               measurementsTrusted: Bool = true) -> ArrivalAlignment? {
        guard let l, let r, l.isFinite, r.isFinite else { return nil }
        let diffMS = (l - r) * 1000   // > 0: left arrives later → delay right
        guard abs(diffMS) >= minimumDelayMS else { return nil }
        let channel: AudioChannel = diffMS > 0 ? .right : .left
        var caveat: String?
        if !measurementsTrusted {
            caveat = "a measurement did not pass its quality checks"
        } else if l <= 0 || r <= 0 || l * 1000 > maximumArrivalMS || r * 1000 > maximumArrivalMS {
            caveat = "an arrival time is implausible (check the loopback cable)"
        } else if abs(diffMS) > ChannelTrim.delayRange.upperBound {
            caveat = String(format: "the speakers differ by %.1f ms, more than the 10 ms range", abs(diffMS))
        }
        return ArrivalAlignment(channel: channel, delayMS: abs(diffMS), reliable: caveat == nil, caveat: caveat)
    }

    /// `alignment` with this suggestion's delays (the delayed channel gets `delayMS`, the other 0); level and polarity
    /// are kept.
    public func applied(to alignment: ChannelAlignment) -> ChannelAlignment {
        var a = alignment
        a[channel].delayMS = delayMS
        a[channel == .left ? .right : .left].delayMS = 0
        return a
    }
}

extension Profile {
    /// The profile with its level trims folded into the per-channel preamps (`preamp + appliedLevelDB`) and the level
    /// trims reset to 0; delay and polarity are kept. What the filter-format exports write (they have no separate
    /// level field). No level trims → `self` unchanged (exact no-op).
    public var alignmentLevelsFolded: Profile {
        guard alignment.hasLevel else { return self }
        var p = self
        let l = eq(for: .left), r = eq(for: .right)
        p.stereoEQ = StereoEQ(left: EQSettings(preampDB: l.preampDB + alignment.appliedLevelDB(.left), filters: l.filters),
                              right: EQSettings(preampDB: r.preampDB + alignment.appliedLevelDB(.right), filters: r.filters))
        p.alignment.left.levelDB = 0
        p.alignment.right.levelDB = 0
        return p
    }

    /// A warning for exporting this profile to a format that cannot hold its delay and/or polarity (nil when nothing
    /// is lost). Level trims are always folded into the preamps, so they are never lost.
    public func alignmentExportWarning(formatName: String, carriesDelay: Bool, carriesPolarity: Bool) -> String? {
        var lost: [String] = []
        if alignment.hasDelay && !carriesDelay { lost.append("channel delay") }
        if alignment.hasPolarity && !carriesPolarity { lost.append("polarity inversion") }
        guard !lost.isEmpty else { return nil }
        return "\(formatName) cannot hold the \(lost.joined(separator: " or ")) (\(alignment.summary)); not exported."
    }
}

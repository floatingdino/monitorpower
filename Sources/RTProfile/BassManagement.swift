import Foundation
import RTCore

// SB2: subwoofers and bass management stored with a profile.
//
// A profile describes one speaker system. With `Profile.bassManagement` set, that system is the profile's main stereo
// pair plus one or more subwoofers on other output channels of the same device:
//
//     L ─┬─ [high-pass, if highPassMains] ─ main EQ ─────────────────────────────► main left
//     R ─┼─ [high-pass, if highPassMains] ─ main EQ ─────────────────────────────► main right
//        └─ (L + R) / 2 ─ low-pass ─ sub EQ ─ level, delay, polarity ─────────────► sub output channel
//
// The crossover, the sub's level, delay and polarity are the speaker system's setup, not room correction: the engine
// keeps them while correction is bypassed (only the EQs are bypassed), so bypass never sends full-range audio to a
// subwoofer or takes the bass away from high-passed mains. The sub's EQ is its own room correction (fitted from a
// measurement of the sub alone, or entered by hand); the main EQ stays the profile's `stereoEQ`.
//
// Not part of any fit: retargeting (T28) keeps it. Absent from the JSON when nil (older profiles decode as nil).
// Output channels are device channels (0-based), so a profile with subwoofers is tied to devices that have those
// channels; the engine drops bass management (and says why) on a device where no subwoofer channel is usable, rather
// than high-passing the mains with nothing to carry the bass.

/// One subwoofer of a bass-managed speaker system.
public struct Subwoofer: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    /// Display name, e.g. "Subwoofer" or "Front sub".
    public var name: String
    /// 0-based output channel of the device the sub is connected to.
    public var outputChannel: Int { didSet { outputChannel = max(0, outputChannel) } }
    /// The sub's own correction (preamp + filters), applied after the crossover low-pass. Bypassed with the main EQ.
    public var eq: EQSettings
    /// Level relative to the mains, dB (clamped to ``levelRange``). Kept while correction is bypassed.
    public var levelDB: Double { didSet { levelDB = ChannelTrim.clamp(levelDB, Self.levelRange) } }
    /// Delay, ms (clamped to ``ChannelTrim/delayRange``). Delay the mains instead (``ChannelAlignment``) when the sub
    /// arrives late.
    public var delayMS: Double { didSet { delayMS = ChannelTrim.clamp(delayMS, ChannelTrim.delayRange) } }
    /// Polarity inverted.
    public var inverted: Bool

    /// Sub level range, dB: wider than a channel trim, since subs are often set well below or above the mains.
    public static let levelRange: ClosedRange<Double> = -20...10

    public init(id: UUID = UUID(), name: String = "Subwoofer", outputChannel: Int, eq: EQSettings = EQSettings(),
                levelDB: Double = 0, delayMS: Double = 0, inverted: Bool = false) {
        self.id = id
        self.name = name
        self.outputChannel = max(0, outputChannel)
        self.eq = eq
        self.levelDB = ChannelTrim.clamp(levelDB, Self.levelRange)
        self.delayMS = ChannelTrim.clamp(delayMS, ChannelTrim.delayRange)
        self.inverted = inverted
    }

    /// Display name with the 1-based output, e.g. "Subwoofer (output 3)".
    public var displayName: String { "\(name) (output \(outputChannel + 1))" }

    private enum CodingKeys: String, CodingKey { case id, name, outputChannel, eq, levelDB, delayMS, inverted }

    /// Lenient: missing values take defaults, out-of-range values are clamped. The output channel is required.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID(),
                  name: try c.decodeIfPresent(String.self, forKey: .name) ?? "Subwoofer",
                  outputChannel: try c.decode(Int.self, forKey: .outputChannel),
                  eq: try c.decodeIfPresent(EQSettings.self, forKey: .eq) ?? EQSettings(),
                  levelDB: try c.decodeIfPresent(Double.self, forKey: .levelDB) ?? 0,
                  delayMS: try c.decodeIfPresent(Double.self, forKey: .delayMS) ?? 0,
                  inverted: try c.decodeIfPresent(Bool.self, forKey: .inverted) ?? false)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(outputChannel, forKey: .outputChannel)
        try c.encode(eq, forKey: .eq)
        try c.encode(levelDB, forKey: .levelDB)
        try c.encode(delayMS, forKey: .delayMS)
        try c.encode(inverted, forKey: .inverted)
    }
}

/// Crossover and subwoofers of a bass-managed speaker system (see the overview above).
public struct BassManagement: Codable, Equatable, Sendable {
    /// Split between the mains and the subwoofers.
    public var crossover: Crossover
    /// High-pass the mains at the crossover (the usual setup). Off = full-range mains with the sub filling in below
    /// (for small subs under full-range speakers; the bass then overlaps).
    public var highPassMains: Bool
    /// The subwoofers (at most ``maxSubwoofers``). Empty = no bass management.
    public var subwoofers: [Subwoofer] { didSet { if subwoofers.count > Self.maxSubwoofers { subwoofers = Array(subwoofers.prefix(Self.maxSubwoofers)) } } }

    /// Most subwoofers per speaker system.
    public static let maxSubwoofers = 4

    public init(crossover: Crossover = Crossover(), highPassMains: Bool = true, subwoofers: [Subwoofer] = []) {
        self.crossover = crossover
        self.highPassMains = highPassMains
        self.subwoofers = Array(subwoofers.prefix(Self.maxSubwoofers))
    }

    /// A single sub on `outputChannel` with the default LR4 crossover at 80 Hz and high-passed mains.
    public static func singleSub(outputChannel: Int, crossover: Crossover = Crossover()) -> BassManagement {
        BassManagement(crossover: crossover, subwoofers: [Subwoofer(outputChannel: outputChannel)])
    }

    /// Has at least one subwoofer (otherwise it changes nothing).
    public var isActive: Bool { !subwoofers.isEmpty }

    /// Sections the mains get in front of their EQ (empty when ``highPassMains`` is off or nothing is active).
    public var mainFilters: [PEQFilter] { isActive && highPassMains ? crossover.highPassFilters : [] }

    /// Sections a subwoofer gets in front of its EQ.
    public var subFilters: [PEQFilter] { crossover.lowPassFilters }

    /// Output channels of the subwoofers, in order.
    public var outputChannels: [Int] { subwoofers.map(\.outputChannel) }

    /// The subwoofers whose output channel is on a device with `deviceOutputChannels` outputs and is not one of
    /// `reserved` (the main pair, other pairs), each channel used at most once; plus a reason for every sub left out.
    public func usableSubwoofers(deviceOutputChannels: Int, reserved: Set<Int>) -> (usable: [Subwoofer], problems: [String]) {
        var used = reserved, ok: [Subwoofer] = [], problems: [String] = []
        for s in subwoofers {
            if s.outputChannel >= deviceOutputChannels {
                problems.append("\(s.displayName) is not on this device (\(deviceOutputChannels) outputs)")
            } else if reserved.contains(s.outputChannel) {
                problems.append("\(s.displayName) overlaps the main speakers or another pair")
            } else if used.contains(s.outputChannel) {
                problems.append("\(s.displayName) shares its output with another subwoofer")
            } else {
                used.insert(s.outputChannel); ok.append(s)
            }
        }
        return (ok, problems)
    }

    /// Short description, e.g. "Sub on output 3 · 80 Hz LR4, mains high-passed".
    public var summary: String {
        guard isActive else { return "None" }
        let subs = subwoofers.count == 1 ? "Sub on output \(subwoofers[0].outputChannel + 1)"
            : "\(subwoofers.count) subs on outputs " + subwoofers.map { String($0.outputChannel + 1) }.joined(separator: ", ")
        let f = String(format: "%.0f Hz", crossover.frequency)
        return "\(subs) · \(f) \(crossover.slope.rawValue.uppercased()), mains \(highPassMains ? "high-passed" : "full range")"
    }

    private enum CodingKeys: String, CodingKey { case crossover, highPassMains, subwoofers }

    /// Lenient: missing values take defaults.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(crossover: try c.decodeIfPresent(Crossover.self, forKey: .crossover) ?? Crossover(),
                  highPassMains: try c.decodeIfPresent(Bool.self, forKey: .highPassMains) ?? true,
                  subwoofers: try c.decodeIfPresent([Subwoofer].self, forKey: .subwoofers) ?? [])
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(crossover, forKey: .crossover)
        try c.encode(highPassMains, forKey: .highPassMains)
        try c.encode(subwoofers, forKey: .subwoofers)
    }
}

extension Profile {
    /// Delays the main speakers for a subwoofer that arrives late (`SubwooferAlignment.mainsDelayMS`): the earlier of
    /// the two channels gets `ms`, the other keeps its own left/right offset on top, so applying the same value twice
    /// changes nothing. Returns false when a channel hit the delay limit (the sub is then not fully aligned).
    @discardableResult
    public mutating func setMainsDelay(forSubwoofer ms: Double) -> Bool {
        let a = alignment
        let shift = max(0, ms) - min(a.left.delayMS, a.right.delayMS)
        let wantL = a.left.delayMS + shift, wantR = a.right.delayMS + shift
        alignment.left.delayMS = wantL
        alignment.right.delayMS = wantR
        return alignment.left.delayMS == wantL && alignment.right.delayMS == wantR
    }

    /// A warning for exporting this profile to a filter format, which carries the main pair only: the crossover and
    /// the subwoofers are not written (nil when the profile has no active bass management).
    public func bassManagementExportWarning(formatName: String) -> String? {
        guard let bm = bassManagement, bm.isActive else { return nil }
        return "\(formatName) carries the main speakers only: the crossover and subwoofer settings (\(bm.summary)) are not exported."
    }
}

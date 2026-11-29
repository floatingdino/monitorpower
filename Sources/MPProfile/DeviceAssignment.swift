import Foundation

/// A stereo pair of **0-based** device output channels (T25), e.g. `ChannelPair(2, 3)` = outputs 3–4 in the app.
///
/// Stored in JSON as a two-element array (`[2, 3]`). The app numbers channels from 1 (``displayName``); the CLI and
/// the engine use 0-based indices like every other channel option.
public struct ChannelPair: Hashable, Comparable, Sendable, Codable, CustomStringConvertible {
    public var left: Int
    public var right: Int

    public init(_ left: Int, _ right: Int) { self.left = left; self.right = right }

    /// The pair for a channel list of exactly two entries (else nil).
    public init?(channels: [Int]) {
        guard channels.count == 2 else { return nil }
        self.init(channels[0], channels[1])
    }

    /// The usual default pair (outputs 1–2).
    public static let front = ChannelPair(0, 1)

    /// `[left, right]`.
    public var channels: [Int] { [left, right] }

    /// "3–4" (1-based, for people).
    public var displayName: String { "\(left + 1)–\(right + 1)" }

    /// "2,3" (0-based, the CLI's spelling).
    public var description: String { "\(left),\(right)" }

    /// Two distinct, non-negative channels.
    public var isWellFormed: Bool { left >= 0 && right >= 0 && left != right }

    /// Whether both channels exist on a device with `outputChannels` outputs.
    public func fits(outputChannels: Int) -> Bool { isWellFormed && max(left, right) < outputChannels }

    /// The aligned pairs of a device: (0,1), (2,3), … (an odd last channel is not part of a pair).
    public static func pairs(outputChannels: Int) -> [ChannelPair] {
        stride(from: 0, to: max(0, outputChannels - 1), by: 2).map { ChannelPair($0, $0 + 1) }
    }

    /// Parses "2,3", "2-3", "2/3" or "2 3" (0-based). Nil when malformed.
    public static func parse(_ text: String) -> ChannelPair? {
        let parts = text.split(whereSeparator: { $0 == "," || $0 == "-" || $0 == " " || $0 == "/" })
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard parts.count == 2, let l = Int(parts[0]), let r = Int(parts[1]) else { return nil }
        let p = ChannelPair(l, r)
        return p.isWellFormed ? p : nil
    }

    public static func < (a: ChannelPair, b: ChannelPair) -> Bool { (a.left, a.right) < (b.left, b.right) }

    public init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        let l = try c.decode(Int.self), r = try c.decode(Int.self)
        self.init(l, r)
        guard isWellFormed else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "channel pair [\(l), \(r)] is not two distinct channels ≥ 0"))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(left); try c.encode(right)
    }
}

/// Identifies an output (device + optional data source + optional channel pair) by plain strings, so MPProfile does
/// not depend on MPAudio.
///
/// - `deviceUID`: Core Audio `kAudioDevicePropertyDeviceUID`. The primary key.
/// - `deviceName`: fallback key used when a rule has no UID (e.g. a UID that changes per USB port
///   or a profile written by hand). Compared case-insensitively, ignoring surrounding whitespace.
/// - `dataSource`: optional qualifier for devices whose outputs share one UID, e.g. the built-in
///   output's "Headphones" vs "Internal Speakers". Compared case-insensitively. A rule without a
///   data source matches any data source of that device.
/// - `pair` (T25): the stereo pair of output channels the rule is for. `nil` (every rule written before T25) means
///   "the device's default pair" (its preferred stereo channels, usually outputs 1–2). A rule with an explicit pair
///   equal to the default pair also addresses the default pair, and wins over a pair-less rule of the same device
///   specificity.
public struct DeviceMatch: Codable, Hashable, Sendable {
    public var deviceUID: String?
    public var deviceName: String?
    public var dataSource: String?
    public var pair: ChannelPair?

    public init(deviceUID: String? = nil, deviceName: String? = nil, dataSource: String? = nil, pair: ChannelPair? = nil) {
        self.deviceUID = deviceUID; self.deviceName = deviceName; self.dataSource = dataSource; self.pair = pair
    }

    /// Match by device UID (optionally qualified by data source and channel pair).
    public static func uid(_ uid: String, dataSource: String? = nil, pair: ChannelPair? = nil) -> DeviceMatch {
        DeviceMatch(deviceUID: uid, dataSource: dataSource, pair: pair)
    }

    /// Match by device name only (fallback rule).
    public static func name(_ name: String, dataSource: String? = nil, pair: ChannelPair? = nil) -> DeviceMatch {
        DeviceMatch(deviceName: name, dataSource: dataSource, pair: pair)
    }

    /// The same rule key for another pair (nil = the default pair).
    public func with(pair: ChannelPair?) -> DeviceMatch {
        var m = self; m.pair = pair; return m
    }

    /// How specific a successful match was; lower raw value wins.
    public enum Specificity: Int, Comparable, Codable, Sendable {
        case uidAndDataSource = 0, uid, nameAndDataSource, name
        public static func < (a: Specificity, b: Specificity) -> Bool { a.rawValue < b.rawValue }
    }

    /// Whether this pair-less rule matches the given output, and how specifically. Rules naming a channel pair
    /// never match here; see ``match(uid:name:dataSource:pair:defaultPair:)``. A rule with a UID is
    /// matched by UID only (its `deviceName` is informational); a rule without a UID is matched
    /// by name. A rule with neither never matches.
    public func match(uid: String?, name: String?, dataSource: String?) -> Specificity? {
        guard pair == nil else { return nil }
        return deviceSpecificity(uid: uid, name: name, dataSource: dataSource)
    }

    /// Whether this rule matches channel pair `wanted` (nil = the default pair) of the given output, given the
    /// device's default pair (nil = unknown). Returns the device specificity and whether the rule names its pair
    /// explicitly (explicit beats pair-less at equal device specificity).
    public func match(uid: String?, name: String?, dataSource: String?, pair wanted: ChannelPair?,
                      defaultPair: ChannelPair?) -> (specificity: Specificity, explicitPair: Bool)? {
        let isDefaultRequest = wanted == nil || wanted == defaultPair
        if let p = pair {
            guard let target = wanted ?? defaultPair, p == target else { return nil }
        } else {
            guard isDefaultRequest else { return nil }
        }
        guard let s = deviceSpecificity(uid: uid, name: name, dataSource: dataSource) else { return nil }
        return (s, pair != nil)
    }

    /// The device part of the match (UID / name / data source), ignoring the pair.
    public func deviceSpecificity(uid: String?, name: String?, dataSource: String?) -> Specificity? {
        let dsOK: Bool
        if let want = self.dataSource {
            guard let have = dataSource, Self.norm(have) == Self.norm(want) else { return nil }
            dsOK = true
        } else { dsOK = false }
        if let wantUID = deviceUID {
            guard let uid, uid == wantUID else { return nil }
            return dsOK ? .uidAndDataSource : .uid
        }
        if let wantName = deviceName {
            guard let name, Self.norm(name) == Self.norm(wantName) else { return nil }
            return dsOK ? .nameAndDataSource : .name
        }
        return nil
    }

    /// Two rules address the same output and pair (used to replace rather than duplicate a rule).
    func sameTarget(as other: DeviceMatch) -> Bool {
        guard pair == other.pair else { return false }
        let ds = dataSource.map(Self.norm) == other.dataSource.map(Self.norm)
        if let u = deviceUID { return u == other.deviceUID && ds }
        guard other.deviceUID == nil, let n = deviceName, let m = other.deviceName else { return false }
        return Self.norm(n) == Self.norm(m) && ds
    }

    static func norm(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
}

/// Binds an output (by `DeviceMatch`) to a profile, and/or marks it bypassed.
///
/// `profileID == nil && !bypassed` is an explicit "no correction" rule that also suppresses the
/// global default for that output. `bypassed` keeps the profile binding so un-bypassing restores it.
///
/// `enabled` (T25) only matters for rules of an additional channel pair (a `match.pair` other than the device's
/// default pair): the engine renders system audio to that pair only while an enabled rule exists. Disabling keeps
/// the profile choice. The default pair is always rendered. Stored only when false (absent = true, as in files
/// written before T25).
public struct ProfileAssignment: Codable, Equatable, Sendable {
    public var match: DeviceMatch
    public var profileID: UUID?
    public var bypassed: Bool
    public var enabled: Bool

    public init(match: DeviceMatch, profileID: UUID?, bypassed: Bool = false, enabled: Bool = true) {
        self.match = match; self.profileID = profileID; self.bypassed = bypassed; self.enabled = enabled
    }

    private enum CodingKeys: String, CodingKey { case match, profileID, bypassed, enabled }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        match = try c.decode(DeviceMatch.self, forKey: .match)
        profileID = try c.decodeIfPresent(UUID.self, forKey: .profileID)
        bypassed = try c.decodeIfPresent(Bool.self, forKey: .bypassed) ?? false
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(match, forKey: .match)
        try c.encodeIfPresent(profileID, forKey: .profileID)
        try c.encode(bypassed, forKey: .bypassed)
        if !enabled { try c.encode(false, forKey: .enabled) }
    }
}

/// All device→profile bindings plus a global default. Persisted as `assignments.json`.
///
/// Resolution precedence for an output (uid, name, dataSource):
/// 1. global bypass → bypassed;
/// 2. the most specific matching rule: UID+data source > UID > name+data source > name
///    (ties: the earliest rule in `assignments`). That rule decides: bypassed, its profile, or
///    explicitly none;
/// 3. no matching rule → `defaultProfileID` (nil = no correction).
///
/// Channel pairs (T25, schema 2): rules may name a stereo pair (`DeviceMatch.pair`). The *default pair* of a device
/// resolves exactly as above (a rule with an explicit pair equal to the default pair beats a pair-less rule of the
/// same device specificity). Any *other* pair is active only while an enabled rule names it; it then uses that
/// rule's profile / bypass, never `defaultProfileID`. Schema-1 files (no pairs) decode unchanged: every rule means
/// "the device's default pair".
public struct AssignmentTable: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public var schemaVersion: Int
    public var assignments: [ProfileAssignment]
    /// Profile applied to outputs that no rule matches.
    public var defaultProfileID: UUID?
    /// Bypass every output regardless of rules.
    public var globalBypass: Bool

    public init(assignments: [ProfileAssignment] = [], defaultProfileID: UUID? = nil, globalBypass: Bool = false) {
        self.schemaVersion = Self.currentSchemaVersion
        self.assignments = assignments; self.defaultProfileID = defaultProfileID; self.globalBypass = globalBypass
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyCodingKey.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: AnyCodingKey("schemaVersion")) ?? 1
        assignments = try c.decodeIfPresent([ProfileAssignment].self, forKey: AnyCodingKey("assignments")) ?? []
        defaultProfileID = try c.decodeIfPresent(UUID.self, forKey: AnyCodingKey("defaultProfileID"))
        globalBypass = try c.decodeIfPresent(Bool.self, forKey: AnyCodingKey("globalBypass")) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: AnyCodingKey.self)
        try c.encode(Self.currentSchemaVersion, forKey: AnyCodingKey("schemaVersion"))
        try c.encode(assignments, forKey: AnyCodingKey("assignments"))
        try c.encodeIfPresent(defaultProfileID, forKey: AnyCodingKey("defaultProfileID"))
        try c.encode(globalBypass, forKey: AnyCodingKey("globalBypass"))
    }

    /// Outcome of resolving an output.
    public struct Resolution: Equatable, Sendable {
        public enum Reason: Equatable, Sendable {
            case globalBypass
            /// A rule matched with this specificity.
            case rule(DeviceMatch.Specificity)
            case globalDefault
            case noMatch
        }
        /// Profile to apply; nil when bypassed or no correction.
        public var profileID: UUID?
        /// True when correction is bypassed for this output.
        public var bypassed: Bool
        /// Why this outcome was chosen.
        public var reason: Reason
        /// The deciding rule, if any.
        public var assignment: ProfileAssignment?
        /// The additional pair resolved (nil = the default pair).
        public var pair: ChannelPair? = nil
        /// Whether the pair is rendered: always true for the default pair; another pair only with an enabled rule.
        public var active: Bool = true
    }

    /// Full resolution with reason for the device's default pair (see type docs for precedence). Explicit-pair rules
    /// take part when their pair is outputs 1–2 (``ChannelPair/front``), the usual default pair.
    public func resolve(uid: String?, name: String?, dataSource: String?) -> Resolution {
        resolve(uid: uid, name: name, dataSource: dataSource, pair: nil, defaultPair: .front)
    }

    /// Resolution for channel pair `pair` of an output (nil = its default pair). `defaultPair` is the device's default
    /// pair (nil = unknown: then only pair-less rules address the default pair).
    public func resolve(uid: String?, name: String?, dataSource: String?, pair: ChannelPair?,
                        defaultPair: ChannelPair?) -> Resolution {
        let isDefault = pair == nil || pair == defaultPair
        let p = isDefault ? nil : pair
        let best = bestRule(uid: uid, name: name, dataSource: dataSource, pair: pair, defaultPair: defaultPair)
        if globalBypass {
            return Resolution(profileID: nil, bypassed: true, reason: .globalBypass, assignment: nil, pair: p,
                              active: isDefault || best?.1.enabled == true)
        }
        if let (s, a) = best {
            return Resolution(profileID: a.bypassed ? nil : a.profileID, bypassed: a.bypassed, reason: .rule(s), assignment: a,
                              pair: p, active: isDefault || a.enabled)
        }
        if isDefault, let d = defaultProfileID {
            return Resolution(profileID: d, bypassed: false, reason: .globalDefault, assignment: nil)
        }
        return Resolution(profileID: nil, bypassed: false, reason: .noMatch, assignment: nil, pair: p, active: isDefault)
    }

    private func bestRule(uid: String?, name: String?, dataSource: String?, pair: ChannelPair?,
                          defaultPair: ChannelPair?) -> (DeviceMatch.Specificity, ProfileAssignment)? {
        var best: (DeviceMatch.Specificity, Bool, ProfileAssignment)?
        for a in assignments {
            guard let m = a.match.match(uid: uid, name: name, dataSource: dataSource, pair: pair, defaultPair: defaultPair)
            else { continue }
            if let b = best {
                // Device specificity first, then an explicit pair beats a pair-less rule; ties: the earliest rule.
                if m.specificity < b.0 || (m.specificity == b.0 && m.explicitPair && !b.1) {
                    best = (m.specificity, m.explicitPair, a)
                }
            } else {
                best = (m.specificity, m.explicitPair, a)
            }
        }
        return best.map { ($0.0, $0.2) }
    }

    /// The additional pairs (other than `defaultPair`) named by rules matching this output, enabled or not, sorted.
    public func additionalPairs(uid: String?, name: String?, dataSource: String?, defaultPair: ChannelPair?) -> [ChannelPair] {
        var set = Set<ChannelPair>()
        for a in assignments {
            guard let p = a.match.pair, p != defaultPair,
                  a.match.deviceSpecificity(uid: uid, name: name, dataSource: dataSource) != nil else { continue }
            set.insert(p)
        }
        return set.sorted()
    }

    /// The profile to apply to an output, or nil (bypassed or no correction).
    public func resolveProfileID(uid: String?, name: String?, dataSource: String?) -> UUID? {
        resolve(uid: uid, name: name, dataSource: dataSource).profileID
    }

    /// Whether the output is bypassed.
    public func isBypassed(uid: String?, name: String?, dataSource: String?) -> Bool {
        resolve(uid: uid, name: name, dataSource: dataSource).bypassed
    }

    /// Binds `profileID` (nil = explicitly none) to `match`, replacing any rule for the same
    /// output (and pair) and keeping its bypass / enabled state.
    public mutating func assign(_ profileID: UUID?, to match: DeviceMatch) {
        if let i = assignments.firstIndex(where: { $0.match.sameTarget(as: match) }) {
            assignments[i].profileID = profileID
            assignments[i].match = match
        } else {
            assignments.append(ProfileAssignment(match: match, profileID: profileID))
        }
    }

    /// Sets the bypass flag for `match`, creating a rule (with no profile) if needed. A newly
    /// created rule inherits nothing, so it also suppresses the global default for that output.
    public mutating func setBypassed(_ bypassed: Bool, for match: DeviceMatch) {
        if let i = assignments.firstIndex(where: { $0.match.sameTarget(as: match) }) {
            assignments[i].bypassed = bypassed
        } else if bypassed {
            assignments.append(ProfileAssignment(match: match, profileID: nil, bypassed: true))
        }
    }

    /// Enables or disables an additional pair's rule (`match.pair` set), creating an enabled rule with no profile
    /// when enabling a pair that has none. Disabling keeps the rule (and its profile) so re-enabling restores it.
    public mutating func setEnabled(_ enabled: Bool, for match: DeviceMatch) {
        if let i = assignments.firstIndex(where: { $0.match.sameTarget(as: match) }) {
            assignments[i].enabled = enabled
        } else if enabled {
            assignments.append(ProfileAssignment(match: match, profileID: nil))
        }
    }

    /// Removes every rule for the same output (and pair) as `match`.
    public mutating func removeAssignment(for match: DeviceMatch) {
        assignments.removeAll { $0.match.sameTarget(as: match) }
    }

    /// Drops all references to a (deleted) profile: rules pointing at it are removed unless
    /// bypassed (those keep the rule with no profile), and the default is cleared.
    public mutating func removeReferences(to profileID: UUID) {
        if defaultProfileID == profileID { defaultProfileID = nil }
        assignments = assignments.compactMap { a in
            guard a.profileID == profileID else { return a }
            return a.bypassed ? ProfileAssignment(match: a.match, profileID: nil, bypassed: true, enabled: a.enabled) : nil
        }
    }
}

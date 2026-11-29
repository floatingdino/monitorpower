import Foundation

/// Identifies an output (device + optional data source) by plain strings, so MPProfile does not
/// depend on MPAudio.
///
/// - `deviceUID`: Core Audio `kAudioDevicePropertyDeviceUID`. The primary key.
/// - `deviceName`: fallback key used when a rule has no UID (e.g. a UID that changes per USB port
///   or a profile written by hand). Compared case-insensitively, ignoring surrounding whitespace.
/// - `dataSource`: optional qualifier for devices whose outputs share one UID, e.g. the built-in
///   output's "Headphones" vs "Internal Speakers". Compared case-insensitively. A rule without a
///   data source matches any data source of that device.
public struct DeviceMatch: Codable, Hashable, Sendable {
    public var deviceUID: String?
    public var deviceName: String?
    public var dataSource: String?

    public init(deviceUID: String? = nil, deviceName: String? = nil, dataSource: String? = nil) {
        self.deviceUID = deviceUID; self.deviceName = deviceName; self.dataSource = dataSource
    }

    /// Match by device UID (optionally qualified by data source).
    public static func uid(_ uid: String, dataSource: String? = nil) -> DeviceMatch {
        DeviceMatch(deviceUID: uid, dataSource: dataSource)
    }

    /// Match by device name only (fallback rule).
    public static func name(_ name: String, dataSource: String? = nil) -> DeviceMatch {
        DeviceMatch(deviceName: name, dataSource: dataSource)
    }

    /// How specific a successful match was; lower raw value wins.
    public enum Specificity: Int, Comparable, Codable, Sendable {
        case uidAndDataSource = 0, uid, nameAndDataSource, name
        public static func < (a: Specificity, b: Specificity) -> Bool { a.rawValue < b.rawValue }
    }

    /// Whether this rule matches the given output, and how specifically. A rule with a UID is
    /// matched by UID only (its `deviceName` is informational); a rule without a UID is matched
    /// by name. A rule with neither never matches.
    public func match(uid: String?, name: String?, dataSource: String?) -> Specificity? {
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

    /// Two rules address the same output (used to replace rather than duplicate a rule).
    func sameTarget(as other: DeviceMatch) -> Bool {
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
public struct ProfileAssignment: Codable, Equatable, Sendable {
    public var match: DeviceMatch
    public var profileID: UUID?
    public var bypassed: Bool

    public init(match: DeviceMatch, profileID: UUID?, bypassed: Bool = false) {
        self.match = match; self.profileID = profileID; self.bypassed = bypassed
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
public struct AssignmentTable: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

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
    }

    /// Full resolution with reason (see type docs for precedence).
    public func resolve(uid: String?, name: String?, dataSource: String?) -> Resolution {
        if globalBypass { return Resolution(profileID: nil, bypassed: true, reason: .globalBypass, assignment: nil) }
        var best: (DeviceMatch.Specificity, ProfileAssignment)?
        for a in assignments {
            guard let s = a.match.match(uid: uid, name: name, dataSource: dataSource) else { continue }
            if best == nil || s < best!.0 { best = (s, a) }
        }
        if let (s, a) = best {
            return Resolution(profileID: a.bypassed ? nil : a.profileID, bypassed: a.bypassed, reason: .rule(s), assignment: a)
        }
        if let d = defaultProfileID {
            return Resolution(profileID: d, bypassed: false, reason: .globalDefault, assignment: nil)
        }
        return Resolution(profileID: nil, bypassed: false, reason: .noMatch, assignment: nil)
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
    /// output and keeping its bypass state.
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

    /// Removes every rule for the same output as `match`.
    public mutating func removeAssignment(for match: DeviceMatch) {
        assignments.removeAll { $0.match.sameTarget(as: match) }
    }

    /// Drops all references to a (deleted) profile: rules pointing at it are removed unless
    /// bypassed (those keep the rule with no profile), and the default is cleared.
    public mutating func removeReferences(to profileID: UUID) {
        if defaultProfileID == profileID { defaultProfileID = nil }
        assignments = assignments.compactMap { a in
            guard a.profileID == profileID else { return a }
            return a.bypassed ? ProfileAssignment(match: a.match, profileID: nil, bypassed: true) : nil
        }
    }
}

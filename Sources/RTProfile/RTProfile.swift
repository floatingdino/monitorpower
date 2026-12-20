import Foundation
import RTCore

/// One output channel of a stereo profile.
public enum AudioChannel: String, Codable, CaseIterable, Sendable {
    case left, right

    /// Zero-based channel index (left = 0, right = 1).
    public var index: Int { self == .left ? 0 : 1 }
}

/// A preamp gain plus a series cascade of PEQ filters: the unit every codec reads and writes.
public struct EQSettings: Codable, Equatable, Sendable {
    /// Broadband gain in dB applied together with the filters (usually ≤ 0 for headroom).
    public var preampDB: Double
    /// Filters in processing order.
    public var filters: [PEQFilter]

    public init(preampDB: Double = 0, filters: [PEQFilter] = []) {
        self.preampDB = preampDB; self.filters = filters
    }

    /// Magnitude/phase of this EQ on `frequencies` (see `FilterCascade.response`).
    public func response(on frequencies: [Double], sampleRate: Double = 48_000) -> FrequencyResponse {
        FilterCascade.response(filters: filters, preampDB: preampDB, frequencies: frequencies, sampleRate: sampleRate)
    }
}

/// Left/right EQ pair. Most profiles are stereo-linked (`left == right`).
public struct StereoEQ: Equatable, Sendable {
    public var left: EQSettings
    public var right: EQSettings

    /// Both channels use the same EQ.
    public init(linked: EQSettings) { left = linked; right = linked }
    /// Independent channel EQs.
    public init(left: EQSettings, right: EQSettings) { self.left = left; self.right = right }

    /// True when both channels are identical.
    public var isLinked: Bool { left == right }

    /// The EQ of one channel.
    public subscript(channel: AudioChannel) -> EQSettings {
        get { channel == .left ? left : right }
        set { if channel == .left { left = newValue } else { right = newValue } }
    }
}

/// Per-channel replacements for a profile's base filters/preamp. A channel with no override uses
/// the base EQ, so `nil` everywhere (the default) means stereo-linked.
public struct ChannelOverrides: Codable, Equatable, Sendable {
    public var left: EQSettings?
    public var right: EQSettings?

    public init(left: EQSettings? = nil, right: EQSettings? = nil) { self.left = left; self.right = right }

    /// The override for `channel`, if any.
    public subscript(channel: AudioChannel) -> EQSettings? {
        get { channel == .left ? left : right }
        set { if channel == .left { left = newValue } else { right = newValue } }
    }
}

/// A snapshot of a measurement stored with a profile.
public struct MeasurementSnapshot: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    /// Free-form label, e.g. "Listening position, 5-point average".
    public var label: String
    public var date: Date
    /// Which channel was measured; nil = both / summed / unknown.
    public var channel: AudioChannel?
    /// The measured response (after mic calibration).
    public var raw: FrequencyResponse
    /// The predicted response with the profile's EQ applied (raw + EQ), if computed.
    public var predictedCorrected: FrequencyResponse?
    /// T34: the per-position responses `raw` was averaged from (nil = not kept: one position, older profiles,
    /// imports). Informational; fitting and retargeting use `raw`. Absent from the JSON when nil.
    public var positions: [PositionResponse]?
    /// T38: how `raw` was measured (nil = not recorded: sweeps before T38, imports). Absent from the JSON when nil.
    public var method: MeasurementMethod?

    /// One microphone position of a multi-position measurement (T34).
    public struct PositionResponse: Codable, Equatable, Sendable {
        /// Spot number on the wizard's position map (1 = centre).
        public var spot: Int
        /// e.g. "Position 2 (left)".
        public var label: String
        /// The position's response (after mic calibration, magnitude only).
        public var raw: FrequencyResponse

        public init(spot: Int, label: String = "", raw: FrequencyResponse) {
            self.spot = spot; self.label = label; self.raw = raw
        }
    }

    public init(id: UUID = UUID(), label: String = "", date: Date = Date(), channel: AudioChannel? = nil,
                raw: FrequencyResponse, predictedCorrected: FrequencyResponse? = nil, positions: [PositionResponse]? = nil,
                method: MeasurementMethod? = nil) {
        self.id = id; self.label = label; self.date = date.roundedToMilliseconds; self.channel = channel
        self.raw = raw; self.predictedCorrected = predictedCorrected; self.positions = positions
        self.method = method
    }
}

/// T38: how a stored measurement was taken. String-backed and open (unknown values from newer builds decode as is).
public struct MeasurementMethod: RawRepresentable, Codable, Hashable, Sendable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    /// Log sweep(s), one or several stepped positions (T34).
    public static let sweep = MeasurementMethod(rawValue: "sweep")
    /// Moving-mic pink-noise average (T38): magnitude only.
    public static let movingMic = MeasurementMethod(rawValue: "movingMic")
}

/// An opaque, string-keyed blob in `Profile.pluginChain`. Reserved for the AU-host task (S01):
/// RTProfile stores and round-trips these without interpreting them.
public struct PluginChainEntry: Codable, Equatable, Sendable {
    /// Identifies the producer/kind of the blob (e.g. "au.chain.output").
    public var key: String
    /// Arbitrary JSON payload.
    public var payload: JSONValue

    public init(key: String, payload: JSONValue) { self.key = key; self.payload = payload }

    /// Stores any `Encodable` value under `key`.
    public init<T: Encodable>(key: String, encoding value: T) throws {
        self.key = key; self.payload = try JSONValue(encoding: value)
    }

    /// Decodes the payload as `T`.
    public func decode<T: Decodable>(as type: T.Type) throws -> T { try payload.decode(as: type) }
}

/// A correction profile: what to apply to one output (speakers, headphones…).
///
/// Persisted as JSON with a `schemaVersion`. Decoding is forward-compatible: missing optional
/// fields take defaults, unknown enum values fall back (`kind` → `.other`, `source` → `.manual`),
/// and unknown top-level keys are kept in `unknownFields` and written back on save. A filter of an
/// unknown kind fails decoding of the whole profile (it is never silently dropped, since that would
/// change what the user hears); `ProfileStore` reports such files instead of loading them.
public struct Profile: Codable, Equatable, Sendable, Identifiable {
    /// Schema version written by this build.
    public static let currentSchemaVersion = 1

    /// What kind of transducer the profile corrects.
    public enum Kind: String, Codable, CaseIterable, Sendable { case speakers, headphones, other }

    /// Where the filters came from.
    public enum Source: String, Codable, CaseIterable, Sendable {
        case measured
        case importedAutoEq = "imported-autoeq"
        case importedFile = "imported-file"
        case manual
    }

    /// Schema version the profile was decoded from (or `currentSchemaVersion` for new profiles).
    /// Encoding always writes `currentSchemaVersion`.
    public var schemaVersion: Int
    public var id: UUID
    public var name: String
    public var kind: Kind
    /// Base filters, used for every channel without an override.
    public var filters: [PEQFilter]
    /// Base preamp in dB.
    public var preampDB: Double
    /// Optional per-channel replacements; nil means stereo-linked.
    public var channelOverrides: ChannelOverrides?
    /// Identifier of the target curve (RTCurves id string), if any.
    public var targetID: String?
    /// Snapshot of the target curve at fit time, so the profile stays meaningful if the target changes.
    public var targetCurve: FrequencyResponse?
    /// Measurements this profile was fitted from.
    public var measurements: [MeasurementSnapshot]
    public var notes: String
    public var createdAt: Date
    public var modifiedAt: Date
    public var source: Source
    /// Opaque extension slot reserved for plugin (AU) chains.
    public var pluginChain: [PluginChainEntry]
    /// Top-level fields this build does not understand, preserved for re-saving.
    public var unknownFields: [String: JSONValue]
    /// Provenance of imported data (currently AutoEq results), JSON key `attribution` (T20).
    ///
    /// Files written before T20 kept it in `unknownFields["autoEqAttribution"]`; decoding moves it
    /// here (and out of `unknownFields`), and encoding writes only the `attribution` key.
    public var attribution: AutoEqAttribution?
    /// How the correction was fitted from `measurements`, so it can be refitted to another target without
    /// recalibrating (T28). nil for imports and profiles saved before T28 (see `Profile.refitPlan()`).
    public var fitRecipe: FitRecipe?
    /// Fitted corrections per target (most recently used first, at most `maxCachedTargetFits`): switching
    /// to a cached target is instant. The active target is `targetID`.
    public var targetFits: [TargetFit]
    /// Bass/treble preference trims layered on top of the fitted correction (T35; JSON key `trims`, written only when
    /// non-zero; older profiles decode as `.zero`). Not part of any fit: retargeting keeps them. The engine and the
    /// exports play `applyingTrims(headroom:)`.
    public var trims: ToneTrims = .zero
    /// Per-channel level, delay and polarity (T43; JSON key `alignment`, written only when not neutral; older
    /// profiles decode as `.none`). Not part of any fit: retargeting keeps it. See `ChannelAlignment`.
    public var alignment: ChannelAlignment = .none
    /// Subwoofers and crossover (SB2; JSON key `bassManagement`, written only when set; older profiles decode as nil).
    /// Not part of any fit: retargeting keeps it. See `BassManagement`.
    public var bassManagement: BassManagement?
    /// Opt-in low-frequency excess-phase correction (T82; JSON key `phaseCorrection`, absent = none, the default).
    /// Not part of the magnitude fit: retargeting keeps it. Adds latency; see `PhaseCorrection`.
    public var phaseCorrection: PhaseCorrection? = nil

    public init(id: UUID = UUID(), name: String, kind: Kind = .speakers, filters: [PEQFilter] = [],
                preampDB: Double = 0, channelOverrides: ChannelOverrides? = nil, targetID: String? = nil,
                targetCurve: FrequencyResponse? = nil, measurements: [MeasurementSnapshot] = [],
                notes: String = "", createdAt: Date = Date(), modifiedAt: Date? = nil,
                source: Source = .manual, pluginChain: [PluginChainEntry] = [],
                attribution: AutoEqAttribution? = nil, fitRecipe: FitRecipe? = nil, targetFits: [TargetFit] = []) {
        self.attribution = attribution
        self.fitRecipe = fitRecipe; self.targetFits = targetFits
        self.schemaVersion = Profile.currentSchemaVersion
        self.id = id; self.name = name; self.kind = kind; self.filters = filters; self.preampDB = preampDB
        self.channelOverrides = channelOverrides; self.targetID = targetID; self.targetCurve = targetCurve
        self.measurements = measurements; self.notes = notes
        self.createdAt = createdAt.roundedToMilliseconds
        self.modifiedAt = (modifiedAt ?? createdAt).roundedToMilliseconds
        self.source = source; self.pluginChain = pluginChain; self.unknownFields = [:]
    }

    /// True when no channel has an override.
    public var isStereoLinked: Bool {
        guard let o = channelOverrides else { return true }
        return o.left == nil && o.right == nil
    }

    /// Base EQ (filters + preamp).
    public var baseEQ: EQSettings {
        get { EQSettings(preampDB: preampDB, filters: filters) }
        set { preampDB = newValue.preampDB; filters = newValue.filters }
    }

    /// The EQ actually applied to `channel` (override if present, else base).
    public func eq(for channel: AudioChannel) -> EQSettings { channelOverrides?[channel] ?? baseEQ }

    /// Both channels' effective EQ. Setting it stores a linked pair as base-only, otherwise
    /// left as base and right as an override.
    public var stereoEQ: StereoEQ {
        get { StereoEQ(left: eq(for: .left), right: eq(for: .right)) }
        set {
            baseEQ = newValue.left
            channelOverrides = newValue.isLinked ? nil : ChannelOverrides(left: nil, right: newValue.right)
        }
    }

    /// Predicted EQ response of `channel` on `frequencies`.
    public func response(on frequencies: [Double], channel: AudioChannel = .left,
                         sampleRate: Double = 48_000) -> FrequencyResponse {
        eq(for: channel).response(on: frequencies, sampleRate: sampleRate)
    }

    /// Sets `modifiedAt` to `date` (millisecond precision).
    public mutating func touch(_ date: Date = Date()) { modifiedAt = date.roundedToMilliseconds }

    // MARK: Codable

    private static let knownKeys: [String] = [
        "schemaVersion", "id", "name", "kind", "filters", "preampDB", "channelOverrides", "targetID",
        "targetCurve", "measurements", "notes", "createdAt", "modifiedAt", "source", "pluginChain",
        "attribution", "fitRecipe", "targetFits", "trims", "alignment", "bassManagement", "phaseCorrection",
    ]

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyCodingKey.self)
        func k(_ s: String) -> AnyCodingKey { AnyCodingKey(s) }
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: k("schemaVersion")) ?? 1
        id = try c.decode(UUID.self, forKey: k("id"))
        name = try c.decodeIfPresent(String.self, forKey: k("name")) ?? "Untitled"
        kind = (try? c.decodeIfPresent(String.self, forKey: k("kind"))).flatMap { $0.flatMap(Kind.init(rawValue:)) } ?? .other
        filters = try c.decodeIfPresent([PEQFilter].self, forKey: k("filters")) ?? []
        preampDB = try c.decodeIfPresent(Double.self, forKey: k("preampDB")) ?? 0
        channelOverrides = try c.decodeIfPresent(ChannelOverrides.self, forKey: k("channelOverrides"))
        targetID = try c.decodeIfPresent(String.self, forKey: k("targetID"))
        targetCurve = try c.decodeIfPresent(FrequencyResponse.self, forKey: k("targetCurve"))
        measurements = try c.decodeIfPresent([MeasurementSnapshot].self, forKey: k("measurements")) ?? []
        notes = try c.decodeIfPresent(String.self, forKey: k("notes")) ?? ""
        let created = try c.decodeIfPresent(Date.self, forKey: k("createdAt")) ?? Date(timeIntervalSince1970: 0)
        createdAt = created
        modifiedAt = try c.decodeIfPresent(Date.self, forKey: k("modifiedAt")) ?? created
        source = (try? c.decodeIfPresent(String.self, forKey: k("source"))).flatMap { $0.flatMap(Source.init(rawValue:)) } ?? .manual
        pluginChain = try c.decodeIfPresent([PluginChainEntry].self, forKey: k("pluginChain")) ?? []
        var unknown = [String: JSONValue]()
        for key in c.allKeys where !Profile.knownKeys.contains(key.stringValue) {
            unknown[key.stringValue] = try c.decode(JSONValue.self, forKey: key)
        }
        attribution = try c.decodeIfPresent(AutoEqAttribution.self, forKey: k("attribution"))
        if let legacy = unknown.removeValue(forKey: AutoEqAttribution.profileFieldKey), attribution == nil {
            // Pre-T20 location. An undecodable legacy value is kept verbatim rather than lost.
            if let a = try? legacy.decode(as: AutoEqAttribution.self) { attribution = a } else {
                unknown[AutoEqAttribution.profileFieldKey] = legacy
            }
        }
        unknownFields = unknown
        fitRecipe = try c.decodeIfPresent(FitRecipe.self, forKey: k("fitRecipe"))
        targetFits = try c.decodeIfPresent([TargetFit].self, forKey: k("targetFits")) ?? []
        trims = try c.decodeIfPresent(ToneTrims.self, forKey: k("trims")) ?? .zero
        alignment = try c.decodeIfPresent(ChannelAlignment.self, forKey: k("alignment")) ?? .none
        bassManagement = try c.decodeIfPresent(BassManagement.self, forKey: k("bassManagement"))
        phaseCorrection = try c.decodeIfPresent(PhaseCorrection.self, forKey: k("phaseCorrection"))
        try validateResponses(codingPath: c.codingPath)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: AnyCodingKey.self)
        func k(_ s: String) -> AnyCodingKey { AnyCodingKey(s) }
        for (key, value) in unknownFields where !Profile.knownKeys.contains(key) {
            try c.encode(value, forKey: k(key))
        }
        try c.encode(Profile.currentSchemaVersion, forKey: k("schemaVersion"))
        try c.encode(id, forKey: k("id"))
        try c.encode(name, forKey: k("name"))
        try c.encode(kind, forKey: k("kind"))
        try c.encode(filters, forKey: k("filters"))
        try c.encode(preampDB, forKey: k("preampDB"))
        try c.encodeIfPresent(channelOverrides, forKey: k("channelOverrides"))
        try c.encodeIfPresent(targetID, forKey: k("targetID"))
        try c.encodeIfPresent(targetCurve, forKey: k("targetCurve"))
        try c.encode(measurements, forKey: k("measurements"))
        try c.encode(notes, forKey: k("notes"))
        try c.encode(createdAt, forKey: k("createdAt"))
        try c.encode(modifiedAt, forKey: k("modifiedAt"))
        try c.encode(source, forKey: k("source"))
        try c.encode(pluginChain, forKey: k("pluginChain"))
        try c.encodeIfPresent(attribution, forKey: k("attribution"))
        try c.encodeIfPresent(fitRecipe, forKey: k("fitRecipe"))
        if !targetFits.isEmpty { try c.encode(targetFits, forKey: k("targetFits")) }
        if !trims.isZero { try c.encode(trims, forKey: k("trims")) }
        if !alignment.isNeutral { try c.encode(alignment, forKey: k("alignment")) }
        try c.encodeIfPresent(bassManagement, forKey: k("bassManagement"))
        try c.encodeIfPresent(phaseCorrection, forKey: k("phaseCorrection"))
    }

    /// Synthesized `FrequencyResponse` decoding bypasses its count preconditions; check here so a
    /// hand-edited or truncated file is rejected at load time instead of crashing later.
    private func validateResponses(codingPath: [CodingKey]) throws {
        var curves: [(String, FrequencyResponse)] = []
        if let t = targetCurve { curves.append(("targetCurve", t)) }
        for (i, m) in measurements.enumerated() {
            curves.append(("measurements[\(i)].raw", m.raw))
            if let p = m.predictedCorrected { curves.append(("measurements[\(i)].predictedCorrected", p)) }
            for (j, p) in (m.positions ?? []).enumerated() { curves.append(("measurements[\(i)].positions[\(j)].raw", p.raw)) }
        }
        for (i, f) in targetFits.enumerated() {
            if let t = f.targetCurve { curves.append(("targetFits[\(i)].targetCurve", t)) }
            for (j, p) in f.predicted.enumerated() { curves.append(("targetFits[\(i)].predicted[\(j)]", p.response)) }
        }
        for (name, r) in curves {
            let ok = r.frequencies.count == r.magnitudeDB.count
                && (r.phaseDeg == nil || r.phaseDeg!.count == r.frequencies.count)
                && r.frequencies.allSatisfy { $0 > 0 && $0.isFinite }
            if !ok {
                throw DecodingError.dataCorrupted(.init(codingPath: codingPath,
                    debugDescription: "\(name): inconsistent frequency response (counts or frequencies)"))
            }
        }
    }
}

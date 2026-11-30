import Foundation
import MPCore

// T37: measurement history per output.
//
// Every measurement saved from the wizard or `mpcal fit --save-profile` (and any `mpcal history add`) is kept as a
// `MeasurementHistoryEntry` in `MeasurementHistoryStore` (`<support>/History/`), keyed by the output it was measured
// on. Entries hold small log-grid magnitude curves (the mic-corrected response per channel and, for multi-position
// measurements, per position), never recordings. Profiles saved before T37 appear through a read-only migration of
// their stored snapshots (`MeasurementHistoryStore.migrate(profiles:assignments:)`).

/// The output a history entry was measured on: device UID + name, optional data source and channel pair.
public struct HistoryOutput: Codable, Hashable, Sendable {
    public var deviceUID: String?
    public var deviceName: String?
    /// e.g. "Headphones" vs "Internal Speakers" on the built-in output.
    public var dataSource: String?
    /// The stereo pair (nil = the device's default pair, or unknown).
    public var pair: ChannelPair?

    public init(deviceUID: String? = nil, deviceName: String? = nil, dataSource: String? = nil, pair: ChannelPair? = nil) {
        self.deviceUID = deviceUID.flatMap { $0.isEmpty ? nil : $0 }
        self.deviceName = deviceName.flatMap { $0.isEmpty ? nil : $0 }
        self.dataSource = dataSource.flatMap { $0.isEmpty ? nil : $0 }
        self.pair = pair
    }

    /// The output an assignment rule addresses.
    public init(match: DeviceMatch) {
        self.init(deviceUID: match.deviceUID, deviceName: match.deviceName, dataSource: match.dataSource, pair: match.pair)
    }

    /// Entries not tied to a known output (e.g. a measured profile that is assigned nowhere).
    public static let unknown = HistoryOutput()

    /// True when neither a UID nor a name is known.
    public var isUnknown: Bool { deviceUID == nil && deviceName == nil }

    /// Grouping key: UID (else lower-cased name), data source and pair. Two entries with the same key are the same output.
    public var key: String {
        let device = deviceUID.map { "uid:\($0)" } ?? deviceName.map { "name:\(Self.norm($0))" } ?? "unknown"
        return device + (dataSource.map { "|ds:\(Self.norm($0))" } ?? "") + (pair.map { "|pair:\($0)" } ?? "")
    }

    /// "Studio Interface — Headphones, outputs 3–4".
    public var displayName: String {
        guard !isUnknown else { return "Not assigned to an output" }
        var s = deviceName ?? deviceUID ?? "?"
        if let d = dataSource { s += " — \(d)" }
        if let p = pair { s += ", outputs \(p.displayName)" }
        return s
    }

    /// The assignment rule key for this output (nil when unknown).
    public var match: DeviceMatch? {
        isUnknown ? nil : DeviceMatch(deviceUID: deviceUID, deviceName: deviceName, dataSource: dataSource, pair: pair)
    }

    /// Whether this entry's output is `uid`/`name`/`dataSource` (UID compared exactly, else name case-insensitively; a
    /// data source on either side must agree when both are known). `pair` nil matches any pair.
    public func matches(uid: String?, name: String?, dataSource ds: String? = nil, pair p: ChannelPair? = nil) -> Bool {
        if let p, pair != p { return false }
        if let a = dataSource, let b = ds, Self.norm(a) != Self.norm(b) { return false }
        if let u = deviceUID, let uid { return u == uid }
        if let n = deviceName, let name { return Self.norm(n) == Self.norm(name) }
        return false
    }

    static func norm(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
}

/// One saved measurement of one output: when, with what, how good, the profile it produced, and its curves.
///
/// Persisted as JSON with a `schemaVersion`; decoding is lenient (missing fields take defaults, an unknown origin
/// reads as `.imported`).
public struct MeasurementHistoryEntry: Codable, Equatable, Sendable, Identifiable {
    public static let currentSchemaVersion = 1
    /// Curves are stored at most this dense (points per octave); denser input is power-smoothed and resampled.
    public static let maxPointsPerOctave: Double = 48

    /// Where the entry came from.
    public enum Origin: String, Codable, CaseIterable, Sendable {
        /// Saved by the app's measurement wizard.
        case wizard
        /// `mpcal fit --save-profile`.
        case mpcal
        /// Read from a profile's stored snapshots (profiles saved before T37).
        case profile
        /// `mpcal history add` (a measurement file).
        case imported

        public var displayName: String {
            switch self {
            case .wizard: return "Measured in the app"
            case .mpcal: return "Measured with mpcal"
            case .profile: return "From a saved profile"
            case .imported: return "Added from a file"
            }
        }
    }

    /// One measured response (one channel, or both together).
    public struct Curve: Codable, Equatable, Sendable, Identifiable {
        /// Equal to the `MeasurementSnapshot.id` it was saved as (so migration never duplicates it).
        public var id: UUID
        /// nil = the ticked channels together / unknown.
        public var channel: AudioChannel?
        public var label: String
        /// Mic-corrected magnitude response (log grid, ≤ `maxPointsPerOctave`, no phase).
        public var response: FrequencyResponse
        /// Per-position responses it was averaged from (T34; nil = one position / not kept).
        public var positions: [MeasurementSnapshot.PositionResponse]?

        public init(id: UUID = UUID(), channel: AudioChannel? = nil, label: String = "", response: FrequencyResponse,
                    positions: [MeasurementSnapshot.PositionResponse]? = nil) {
            self.id = id; self.channel = channel; self.label = label
            self.response = MeasurementHistoryEntry.compact(response)
            self.positions = positions.map { ps in
                ps.map { MeasurementSnapshot.PositionResponse(spot: $0.spot, label: $0.label, raw: MeasurementHistoryEntry.compact($0.raw)) }
            }
        }

        /// The curve as a profile snapshot (same id).
        public func snapshot(date: Date) -> MeasurementSnapshot {
            MeasurementSnapshot(id: id, label: label, date: date, channel: channel, raw: response, positions: positions)
        }
    }

    /// Sweep settings the measurement used (all optional: older sources don't know them).
    public struct Sweep: Codable, Equatable, Sendable {
        public var durationSeconds: Double?
        public var repeats: Int?
        public var levelDBFS: Double?
        public var sampleRate: Double?
        public var startFrequency: Double?
        public var endFrequency: Double?

        public init(durationSeconds: Double? = nil, repeats: Int? = nil, levelDBFS: Double? = nil, sampleRate: Double? = nil,
                    startFrequency: Double? = nil, endFrequency: Double? = nil) {
            self.durationSeconds = durationSeconds; self.repeats = repeats; self.levelDBFS = levelDBFS
            self.sampleRate = sampleRate; self.startFrequency = startFrequency; self.endFrequency = endFrequency
        }

        /// "6 s × 2, −30 dBFS, 48 kHz".
        public var summary: String {
            var parts: [String] = []
            if let d = durationSeconds { parts.append(String(format: "%g s", d) + ((repeats ?? 1) > 1 ? " × \(repeats!)" : "")) }
            if let l = levelDBFS { parts.append(String(format: "%.0f dBFS", l)) }
            if let r = sampleRate { parts.append(String(format: "%g kHz", r / 1000)) }
            return parts.joined(separator: ", ")
        }
    }

    /// The measurement's quality, summarised.
    public struct Quality: Codable, Equatable, Sendable {
        /// "pass", "warn" or "fail" (nil = unknown).
        public var verdict: String?
        public var usableRangeMin: Double?
        public var usableRangeMax: Double?
        /// Plain-language issues (at most a handful).
        public var notes: [String]

        public init(verdict: String? = nil, usableRange: ClosedRange<Double>? = nil, notes: [String] = []) {
            self.verdict = verdict
            usableRangeMin = usableRange?.lowerBound; usableRangeMax = usableRange?.upperBound
            self.notes = notes
        }

        public var usableRange: ClosedRange<Double>? {
            guard let lo = usableRangeMin, let hi = usableRangeMax, hi > lo, lo > 0 else { return nil }
            return lo...hi
        }

        private enum CodingKeys: String, CodingKey { case verdict, usableRangeMin, usableRangeMax, notes }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            verdict = try c.decodeIfPresent(String.self, forKey: .verdict)
            usableRangeMin = try c.decodeIfPresent(Double.self, forKey: .usableRangeMin)
            usableRangeMax = try c.decodeIfPresent(Double.self, forKey: .usableRangeMax)
            notes = try c.decodeIfPresent([String].self, forKey: .notes) ?? []
        }

        /// Reads the wizard's stored `QualityReport` JSON (`Profile.unknownFields["measurementQuality"]`): verdict as
        /// a number (0 pass, 1 warn, 2 fail) or a name, `usableRange.lowerBound/upperBound`, issue messages.
        public init?(qualityReportJSON json: JSONValue?) {
            guard case .object(let q)? = json else { return nil }
            var v: String?
            switch q["verdict"] {
            case .number(let n)?: v = ["pass", "warn", "fail"][min(max(Int(n), 0), 2)]
            case .string(let s)?: v = s
            default: v = nil
            }
            var range: ClosedRange<Double>?
            if case .object(let r)? = q["usableRange"], case .number(let lo)? = r["lowerBound"], case .number(let hi)? = r["upperBound"],
               hi > lo, lo > 0 { range = lo...hi }
            var notes: [String] = []
            if case .array(let issues)? = q["issues"] {
                for case .object(let i) in issues { if case .string(let m)? = i["message"] { notes.append(m) } }
            }
            self.init(verdict: v, usableRange: range, notes: Array(notes.prefix(5)))
        }
    }

    public var schemaVersion: Int
    public var id: UUID
    public var date: Date
    public var output: HistoryOutput
    /// Device output channels driven (0-based), if known.
    public var outputChannels: [Int]?
    public var origin: Origin
    /// e.g. "3-position average".
    public var label: String
    /// Microphone calibration file name/id used (nil = none or unknown).
    public var micCalibration: String?
    public var micCalibrationInverted: Bool
    /// Input device name, if known.
    public var inputDevice: String?
    public var sweep: Sweep?
    public var quality: Quality?
    /// The profile this measurement produced (if any) and its name / target at save time.
    public var profileID: UUID?
    public var profileName: String?
    public var targetID: String?
    public var curves: [Curve]
    public var notes: String

    public init(id: UUID = UUID(), date: Date, output: HistoryOutput, outputChannels: [Int]? = nil, origin: Origin,
                label: String = "", micCalibration: String? = nil, micCalibrationInverted: Bool = false,
                inputDevice: String? = nil, sweep: Sweep? = nil, quality: Quality? = nil, profileID: UUID? = nil,
                profileName: String? = nil, targetID: String? = nil, curves: [Curve], notes: String = "") {
        schemaVersion = Self.currentSchemaVersion
        self.id = id; self.date = date.roundedToMilliseconds; self.output = output; self.outputChannels = outputChannels
        self.origin = origin; self.label = label; self.micCalibration = micCalibration
        self.micCalibrationInverted = micCalibrationInverted; self.inputDevice = inputDevice; self.sweep = sweep
        self.quality = quality; self.profileID = profileID; self.profileName = profileName; self.targetID = targetID
        self.curves = curves; self.notes = notes
    }

    /// An entry for a saved profile's measurement(s): one curve per snapshot (same ids), the profile's quality report
    /// when the caller passes none, and its mic calibration from the notes ("Mic calibration: <id>.") when not given.
    public init(profile p: Profile, output: HistoryOutput, origin: Origin, date: Date? = nil, outputChannels: [Int]? = nil,
                micCalibration: String? = nil, micCalibrationInverted: Bool? = nil, inputDevice: String? = nil,
                sweep: Sweep? = nil, quality: Quality? = nil) {
        let snaps = p.measurements
        let curves = snaps.map { Curve(id: $0.id, channel: $0.channel, label: $0.label, response: $0.raw, positions: $0.positions) }
        let noteCal = Self.micCalibration(fromNotes: p.notes)
        let positions = snaps.map { $0.positions?.count ?? 1 }.max() ?? 1
        let label = snaps.count == 1 ? snaps[0].label
            : (positions > 1 ? "Left/right, \(positions)-position average" : (snaps.isEmpty ? "" : "Left and right speakers"))
        self.init(date: date ?? snaps.map(\.date).max() ?? p.createdAt, output: output, outputChannels: outputChannels,
                  origin: origin, label: label, micCalibration: micCalibration ?? noteCal?.id,
                  micCalibrationInverted: micCalibrationInverted ?? noteCal?.inverted ?? false, inputDevice: inputDevice,
                  sweep: sweep, quality: quality ?? Quality(qualityReportJSON: p.unknownFields[Profile.measurementQualityFieldKey]),
                  profileID: p.id, profileName: p.name, targetID: p.targetID, curves: curves)
    }

    /// Number of microphone positions (1 when not kept).
    public var positionCount: Int { curves.map { $0.positions?.count ?? 1 }.max() ?? 1 }

    /// The curve for `channel` (nil channel = the together/unknown curve), falling back to the first curve.
    public func curve(for channel: AudioChannel?) -> Curve? {
        curves.first { $0.channel == channel } ?? (channel == nil ? curves.first : nil)
    }

    /// Has both a left and a right curve.
    public var isLeftRight: Bool { curves.contains { $0.channel == .left } && curves.contains { $0.channel == .right } }

    // MARK: Codable

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, date, output, outputChannels, origin, label, micCalibration, micCalibrationInverted,
             inputDevice, sweep, quality, profileID, profileName, targetID, curves, notes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        id = try c.decode(UUID.self, forKey: .id)
        date = try c.decodeIfPresent(Date.self, forKey: .date) ?? Date(timeIntervalSince1970: 0)
        output = try c.decodeIfPresent(HistoryOutput.self, forKey: .output) ?? .unknown
        outputChannels = try c.decodeIfPresent([Int].self, forKey: .outputChannels)
        origin = (try? c.decodeIfPresent(String.self, forKey: .origin)).flatMap { $0.flatMap(Origin.init(rawValue:)) } ?? .imported
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        micCalibration = try c.decodeIfPresent(String.self, forKey: .micCalibration)
        micCalibrationInverted = try c.decodeIfPresent(Bool.self, forKey: .micCalibrationInverted) ?? false
        inputDevice = try c.decodeIfPresent(String.self, forKey: .inputDevice)
        sweep = try c.decodeIfPresent(Sweep.self, forKey: .sweep)
        quality = try c.decodeIfPresent(Quality.self, forKey: .quality)
        profileID = try c.decodeIfPresent(UUID.self, forKey: .profileID)
        profileName = try c.decodeIfPresent(String.self, forKey: .profileName)
        targetID = try c.decodeIfPresent(String.self, forKey: .targetID)
        curves = try c.decodeIfPresent([Curve].self, forKey: .curves) ?? []
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        // Synthesized FrequencyResponse decoding skips its preconditions: reject inconsistent curves here.
        for (i, curve) in curves.enumerated() {
            for (name, r) in [("curves[\(i)].response", curve.response)] + (curve.positions ?? []).enumerated().map({ ("curves[\(i)].positions[\($0.offset)]", $0.element.raw) }) {
                guard r.frequencies.count == r.magnitudeDB.count, r.frequencies.allSatisfy({ $0 > 0 && $0.isFinite }),
                      r.phaseDeg == nil || r.phaseDeg!.count == r.frequencies.count else {
                    throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath,
                                                            debugDescription: "\(name): inconsistent frequency response"))
                }
            }
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.currentSchemaVersion, forKey: .schemaVersion)
        try c.encode(id, forKey: .id)
        try c.encode(date, forKey: .date)
        try c.encode(output, forKey: .output)
        try c.encodeIfPresent(outputChannels, forKey: .outputChannels)
        try c.encode(origin, forKey: .origin)
        try c.encode(label, forKey: .label)
        try c.encodeIfPresent(micCalibration, forKey: .micCalibration)
        if micCalibrationInverted { try c.encode(true, forKey: .micCalibrationInverted) }
        try c.encodeIfPresent(inputDevice, forKey: .inputDevice)
        try c.encodeIfPresent(sweep, forKey: .sweep)
        try c.encodeIfPresent(quality, forKey: .quality)
        try c.encodeIfPresent(profileID, forKey: .profileID)
        try c.encodeIfPresent(profileName, forKey: .profileName)
        try c.encodeIfPresent(targetID, forKey: .targetID)
        try c.encode(curves, forKey: .curves)
        if !notes.isEmpty { try c.encode(notes, forKey: .notes) }
    }

    // MARK: Helpers

    /// Magnitude only, finite points only, and at most `maxPointsPerOctave` (denser curves are 1/48-octave power
    /// smoothed and resampled on a log grid over their own range).
    public static func compact(_ r: FrequencyResponse) -> FrequencyResponse {
        let idx = r.frequencies.indices.filter { r.frequencies[$0] > 0 && r.frequencies[$0].isFinite && r.magnitudeDB[$0].isFinite }
        let clean = FrequencyResponse(frequencies: idx.map { r.frequencies[$0] }, magnitudeDB: idx.map { r.magnitudeDB[$0] })
        guard clean.count > 2, let lo = clean.frequencies.first, let hi = clean.frequencies.last, hi > lo else { return clean }
        let octaves = log2(hi / lo)
        guard Double(clean.count) / max(octaves, 1e-9) > maxPointsPerOctave * 1.05 else { return clean }
        let grid = FrequencyGrid.logSpaced(fmin: lo, fmax: hi, pointsPerOctave: maxPointsPerOctave)
        let smooth = clean.smoothed(octaveFraction: Int(maxPointsPerOctave))
        return smooth.resampled(to: grid) ?? clean
    }

    /// The wizard's "Mic calibration: <id> (inverted)." note in a profile's notes.
    static func micCalibration(fromNotes notes: String) -> (id: String, inverted: Bool)? {
        guard let r = notes.range(of: "Mic calibration: ") else { return nil }
        var rest = String(notes[r.upperBound...])
        if let end = rest.range(of: ".", options: .backwards) { rest = String(rest[..<end.lowerBound]) }
        let inverted = rest.hasSuffix(" (inverted)")
        if inverted { rest = String(rest.dropLast(" (inverted)".count)) }
        rest = rest.trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? nil : (rest, inverted)
    }
}

// MARK: - Using a history entry as a profile's measurement

/// Why a history entry can't become a profile's measurement.
public enum HistoryUseError: Error, Equatable, LocalizedError, CustomStringConvertible {
    case incompatible(String)
    public var description: String { switch self { case .incompatible(let s): return s } }
    public var errorDescription: String? { description }
}

extension Profile {
    /// This profile with `entry`'s curves as its stored measurement, ready for a refit (`retargeted(to:refit:true…)`):
    /// the snapshots are replaced (ids = the entry's curve ids), the fit recipe points at them (its settings kept, the
    /// usable range taken from the entry when known), and cached target fits are dropped since they belong to the old
    /// measurement. The EQ itself is unchanged until the refit. Throws when the entry's channels don't fit the
    /// profile's fit mode (one curve for a single fit; left and right for left/right fits).
    public func replacingMeasurement(with entry: MeasurementHistoryEntry) throws -> Profile {
        let plan: RefitPlan
        do { plan = try refitPlan() } catch { throw HistoryUseError.incompatible((error as? RetargetError)?.description ?? "\(error)") }
        guard plan.basis != .filterResponse else {
            throw HistoryUseError.incompatible("“\(name)” has no stored measurement to replace.")
        }
        var p = self
        let ids: [UUID]
        switch plan.recipe.mode {
        case .single:
            guard let c = entry.curves.count == 1 ? entry.curves.first : entry.curves.first(where: { $0.channel == nil }) else {
                throw HistoryUseError.incompatible("This measurement has separate left and right curves, but “\(name)” is fitted from one measurement.")
            }
            p.measurements = [c.snapshot(date: entry.date)]
            ids = [c.id]
        case .separate, .linked:
            guard let l = entry.curves.first(where: { $0.channel == .left }), let r = entry.curves.first(where: { $0.channel == .right }) else {
                throw HistoryUseError.incompatible("“\(name)” is fitted from separate left and right measurements; this measurement has only one curve.")
            }
            p.measurements = [l.snapshot(date: entry.date), r.snapshot(date: entry.date)]
            ids = [l.id, r.id]
        }
        if var recipe = fitRecipe {
            recipe.measurementIDs = ids
            if let u = entry.quality?.usableRange { recipe.usableRangeMin = u.lowerBound; recipe.usableRangeMax = u.upperBound }
            p.fitRecipe = recipe
        }
        if let q = entry.quality, case .object(var obj)? = p.unknownFields[Profile.measurementQualityFieldKey] {
            // Keep the stored quality report's usable range in step with the new measurement (pre-T28 inference reads it).
            if let u = q.usableRange { obj["usableRange"] = .object(["lowerBound": .number(u.lowerBound), "upperBound": .number(u.upperBound)]) }
            p.unknownFields[Profile.measurementQualityFieldKey] = .object(obj)
        }
        p.targetFits = []
        return p
    }
}

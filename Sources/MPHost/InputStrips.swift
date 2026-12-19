import Foundation
import MPAudio

// Per-input realtime effects (T27): the persisted model. An input device's channels are grouped into *input strips*
// (one mono channel or a stereo pair each); every strip has its own Audio Unit chain, trim, mute, pan/balance and
// routes. Stored per input device in its own JSON file (`input-strips.json`), separate from output-correction
// profiles. The realtime side is `InputFXRenderer` / `InputFXEngine` / `InputFXSession`; see docs/host.md.

/// Which input channels a strip takes.
public enum InputStripLayout: Codable, Equatable, Hashable, Sendable {
    /// One channel (0-based).
    case mono(channel: Int)
    /// Two channels (0-based) processed as a stereo pair.
    case stereo(left: Int, right: Int)

    /// The channels, in processing order.
    public var channels: [Int] {
        switch self {
        case let .mono(c): return [c]
        case let .stereo(l, r): return [l, r]
        }
    }

    /// 1 (mono) or 2 (stereo).
    public var width: Int { channels.count }
    public var isStereo: Bool { width == 2 }

    /// 1-based label, e.g. "In 3" or "In 1–2".
    public var displayName: String {
        switch self {
        case let .mono(c): return "In \(c + 1)"
        case let .stereo(l, r): return r == l + 1 ? "In \(l + 1)–\(r + 1)" : "In \(l + 1)+\(r + 1)"
        }
    }
}

/// Where a strip's processed signal goes.
public enum InputStripDestination: Codable, Equatable, Hashable, Sendable {
    /// One output channel or a pair of an output device. Mono strips are panned, stereo strips balanced.
    /// Physical outputs pass the ``LoudspeakerPolicy`` (headphones only, or confirmed) and need the caller's
    /// `allowPhysicalOutput`.
    case monitor(deviceUID: String, channels: [Int])
    /// Hear-yourself monitoring on headphones (sidetone rules): same safety as `monitor`, no pan — a mono strip
    /// goes to both ears at unity, a stereo strip as it is.
    case sidetone(deviceUID: String, channels: [Int])
    /// The driver's hidden "MonitorPower Mic Feed" → visible "MonitorPower Mic" input for other apps (needs the
    /// optional T18 driver; virtual, so no physical-output permission). No pan, like `sidetone`.
    case processedMic

    public enum Kind: String, Codable, Sendable, CaseIterable { case monitor, sidetone, processedMic }

    public var kind: Kind {
        switch self {
        case .monitor: return .monitor
        case .sidetone: return .sidetone
        case .processedMic: return .processedMic
        }
    }

    /// Output device (Mic Feed for `processedMic`).
    public var deviceUID: String {
        switch self {
        case let .monitor(u, _), let .sidetone(u, _): return u
        case .processedMic: return MonitorPowerVirtualDevice.micFeedUID
        }
    }

    /// 0-based output channels (1 or 2).
    public var channels: [Int] {
        switch self {
        case let .monitor(_, c), let .sidetone(_, c): return c
        case .processedMic: return [0, 1]
        }
    }

    /// Only monitor routes follow the strip's pan/balance.
    public var appliesPan: Bool { kind == .monitor }
}

/// One send of a strip to a destination.
public struct InputStripRoute: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var destination: InputStripDestination
    /// Send level, dB (−60…+12).
    public var levelDB: Double
    public var enabled: Bool

    public init(id: UUID = UUID(), destination: InputStripDestination, levelDB: Double = 0, enabled: Bool = true) {
        self.id = id; self.destination = destination; self.levelDB = levelDB; self.enabled = enabled
    }

    enum CodingKeys: String, CodingKey { case id, destination, levelDB, enabled }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        destination = try c.decode(InputStripDestination.self, forKey: .destination)
        levelDB = (try? c.decodeIfPresent(Double.self, forKey: .levelDB)) ?? 0
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
    }
}

/// One input strip: channels, own effect chain, trim, mute, pan/balance, routes.
public struct InputStrip: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var layout: InputStripLayout
    /// Own Audio Unit chain (role `input.strip.<id>`); nil = no plug-ins.
    public var chain: PluginChainState?
    /// Input trim before the chain, dB (−60…+24).
    public var gainDB: Double
    public var muted: Bool
    /// Mono: pan (−1 left … +1 right, constant power). Stereo: balance (linear, unity in the centre).
    public var pan: Double
    /// The whole chain bypassed (crossfaded, then not rendered).
    public var fxBypassed: Bool
    public var routes: [InputStripRoute]

    public init(id: UUID = UUID(), name: String? = nil, layout: InputStripLayout, chain: PluginChainState? = nil,
                gainDB: Double = 0, muted: Bool = false, pan: Double = 0, fxBypassed: Bool = false,
                routes: [InputStripRoute] = []) {
        self.id = id; self.name = name ?? layout.displayName; self.layout = layout; self.chain = chain
        self.gainDB = gainDB; self.muted = muted; self.pan = pan; self.fxBypassed = fxBypassed; self.routes = routes
    }

    /// Chain role used in the strip's `PluginChainState`.
    public var chainRole: String { "input.strip.\(id.uuidString)" }

    enum CodingKeys: String, CodingKey { case id, name, layout, chain, gainDB, muted, pan, fxBypassed, routes }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        layout = try c.decode(InputStripLayout.self, forKey: .layout)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? layout.displayName
        chain = try? c.decodeIfPresent(PluginChainState.self, forKey: .chain)
        gainDB = (try? c.decodeIfPresent(Double.self, forKey: .gainDB)) ?? 0
        muted = (try? c.decodeIfPresent(Bool.self, forKey: .muted)) ?? false
        pan = (try? c.decodeIfPresent(Double.self, forKey: .pan)) ?? 0
        fxBypassed = (try? c.decodeIfPresent(Bool.self, forKey: .fxBypassed)) ?? false
        routes = (try? c.decodeIfPresent([InputStripRoute].self, forKey: .routes)) ?? []
    }
}

/// The strips of one input device.
public struct InputDeviceStrips: Codable, Equatable, Sendable {
    public var deviceUID: String
    /// Last known name (for display while the device is absent).
    public var deviceName: String
    /// Input channel count when last configured (validation uses the live count when present).
    public var channelCount: Int
    public var strips: [InputStrip]
    /// IO buffer request for the input-effects engines of this device. Default 64 frames: listen-back on a
    /// Scarlett 2i4 measured 6.3 ms at 64 vs 9.0 ms at 128 (HAL path, 48 kHz) for ≤ 0.1 % callback load.
    public var ioBufferFrames: Int
    /// The user turned input effects on for this device (restored only on explicit app logic, never in safe mode).
    public var enabled: Bool

    public static let defaultIOBufferFrames = 64
    /// The default before schema 2; saved schema-1 documents carrying it move to ``defaultIOBufferFrames``.
    static let legacyDefaultIOBufferFrames = 128

    public init(deviceUID: String, deviceName: String, channelCount: Int, strips: [InputStrip] = [],
                ioBufferFrames: Int = InputDeviceStrips.defaultIOBufferFrames, enabled: Bool = false) {
        self.deviceUID = deviceUID; self.deviceName = deviceName; self.channelCount = channelCount
        self.strips = strips; self.ioBufferFrames = ioBufferFrames; self.enabled = enabled
    }

    enum CodingKeys: String, CodingKey { case deviceUID, deviceName, channelCount, strips, ioBufferFrames, enabled }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceUID = try c.decode(String.self, forKey: .deviceUID)
        deviceName = (try? c.decodeIfPresent(String.self, forKey: .deviceName)) ?? deviceUID
        channelCount = (try? c.decodeIfPresent(Int.self, forKey: .channelCount)) ?? 0
        strips = (try? c.decodeIfPresent([InputStrip].self, forKey: .strips)) ?? []
        ioBufferFrames = (try? c.decodeIfPresent(Int.self, forKey: .ioBufferFrames)) ?? Self.defaultIOBufferFrames
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
    }

    public func strip(id: UUID) -> InputStrip? { strips.first { $0.id == id } }
}

/// Everything in `input-strips.json`.
public struct InputStripsDocument: Codable, Equatable, Sendable {
    /// 2: the input-effects IO buffer default went from 128 to 64 frames (schema-1 devices at 128 are migrated; the
    /// buffer has no UI, so 128 there was always the old default).
    public static let currentSchemaVersion = 2
    public var schemaVersion: Int
    public var devices: [InputDeviceStrips]

    public init(devices: [InputDeviceStrips] = []) {
        schemaVersion = Self.currentSchemaVersion
        self.devices = devices
    }

    enum CodingKeys: String, CodingKey { case schemaVersion, devices }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? c.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? Self.currentSchemaVersion
        devices = (try? c.decodeIfPresent([InputDeviceStrips].self, forKey: .devices)) ?? []
        if schemaVersion < 2 {
            for i in devices.indices where devices[i].ioBufferFrames == InputDeviceStrips.legacyDefaultIOBufferFrames {
                devices[i].ioBufferFrames = InputDeviceStrips.defaultIOBufferFrames
            }
        }
        schemaVersion = max(schemaVersion, Self.currentSchemaVersion)
    }

    /// The configuration of one input device (nil = none yet). Setting nil removes it.
    public subscript(deviceUID uid: String) -> InputDeviceStrips? {
        get { devices.first { $0.deviceUID == uid } }
        set {
            if let i = devices.firstIndex(where: { $0.deviceUID == uid }) {
                if let newValue { devices[i] = newValue } else { devices.remove(at: i) }
            } else if let newValue {
                devices.append(newValue)
            }
        }
    }
}

// MARK: - Grouping validation and presets

/// Problems in a channel grouping.
public enum InputStripGroupingError: Error, Equatable, Sendable, CustomStringConvertible {
    case channelOutOfRange(strip: UUID, channel: Int, available: Int)
    case channelUsedTwice(channel: Int, strips: [UUID])
    /// A stereo strip whose left and right are the same channel.
    case stereoNeedsTwoChannels(strip: UUID)
    case duplicateStripID(UUID)
    /// A route with no channels, more than two, a negative channel or a repeated one.
    case invalidRouteChannels(strip: UUID, route: UUID)

    public var description: String {
        switch self {
        case let .channelOutOfRange(_, c, n): return "Input \(c + 1) does not exist (the device has \(n) inputs)"
        case let .channelUsedTwice(c, s): return "Input \(c + 1) is used by \(s.count) strips; each input can be in one strip only"
        case .stereoNeedsTwoChannels: return "A stereo strip needs two different inputs"
        case .duplicateStripID: return "Two strips share one id"
        case .invalidRouteChannels: return "A route needs one or two different output channels"
        }
    }
}

/// Pure grouping rules: validation (no channel twice, all within the device) and the quick presets.
public enum InputStripGrouping {
    /// Every problem in `strips` for a device with `channelCount` inputs (empty = valid).
    public static func validate(_ strips: [InputStrip], channelCount: Int) -> [InputStripGroupingError] {
        var errors: [InputStripGroupingError] = []
        var owners: [Int: [UUID]] = [:]
        var ids = Set<UUID>()
        for s in strips {
            if !ids.insert(s.id).inserted { errors.append(.duplicateStripID(s.id)) }
            if case let .stereo(l, r) = s.layout, l == r { errors.append(.stereoNeedsTwoChannels(strip: s.id)) }
            for c in Set(s.layout.channels).sorted() {
                if c < 0 || c >= channelCount { errors.append(.channelOutOfRange(strip: s.id, channel: c, available: channelCount)) }
                owners[c, default: []].append(s.id)
            }
            for r in s.routes {
                let ch = r.destination.channels
                if ch.isEmpty || ch.count > 2 || ch.contains(where: { $0 < 0 }) || Set(ch).count != ch.count {
                    errors.append(.invalidRouteChannels(strip: s.id, route: r.id))
                }
            }
        }
        for c in owners.keys.sorted() where owners[c]!.count > 1 {
            errors.append(.channelUsedTwice(channel: c, strips: owners[c]!))
        }
        return errors
    }

    /// Inputs not used by any strip.
    public static func unusedChannels(_ strips: [InputStrip], channelCount: Int) -> [Int] {
        let used = Set(strips.flatMap(\.layout.channels))
        return (0..<max(0, channelCount)).filter { !used.contains($0) }
    }

    public enum Preset: String, Sendable, CaseIterable {
        /// One mono strip per input.
        case allMono
        /// Inputs 1–2, 3–4, …; an odd last input becomes a mono strip.
        case stereoPairs
    }

    /// Layouts of a preset.
    public static func layouts(_ preset: Preset, channelCount: Int) -> [InputStripLayout] {
        let n = max(0, channelCount)
        switch preset {
        case .allMono:
            return (0..<n).map { .mono(channel: $0) }
        case .stereoPairs:
            return stride(from: 0, to: n, by: 2).map { $0 + 1 < n ? .stereo(left: $0, right: $0 + 1) : .mono(channel: $0) }
        }
    }

    /// Applies a preset. Existing strips with exactly the same layout are kept (with their chain, levels and routes);
    /// new strips copy the routes of the first existing strip that has any, so a regroup does not silence the inputs.
    public static func apply(_ preset: Preset, to existing: [InputStrip], channelCount: Int) -> [InputStrip] {
        let templateRoutes = existing.first(where: { !$0.routes.isEmpty })?.routes ?? []
        return layouts(preset, channelCount: channelCount).map { layout in
            if let keep = existing.first(where: { $0.layout == layout }) { return keep }
            return InputStrip(layout: layout, routes: templateRoutes.map { InputStripRoute(destination: $0.destination, levelDB: $0.levelDB, enabled: $0.enabled) })
        }
    }

    /// Lowest unused input as a mono layout, or the lowest adjacent unused pair as stereo (nil when none fits).
    public static func nextFreeLayout(stereo: Bool, in strips: [InputStrip], channelCount: Int) -> InputStripLayout? {
        let free = unusedChannels(strips, channelCount: channelCount)
        if !stereo { return free.first.map { .mono(channel: $0) } }
        let set = Set(free)
        if let l = free.first(where: { set.contains($0 + 1) }) { return .stereo(left: l, right: l + 1) }
        return free.count >= 2 ? .stereo(left: free[0], right: free[1]) : nil
    }
}

// MARK: - Store

/// `input-strips.json`: the per-input-device strip configurations, next to (but separate from) the profile store.
/// Atomic writes; a missing file reads as an empty document.
public final class InputStripStore: @unchecked Sendable {
    public static let fileName = "input-strips.json"
    public let url: URL
    private let lock = NSLock()

    public init(url: URL) { self.url = url }
    /// The file in a support directory.
    public convenience init(directory: URL) { self.init(url: directory.appendingPathComponent(Self.fileName)) }

    public func load() throws -> InputStripsDocument {
        try lock.withLock {
            guard FileManager.default.fileExists(atPath: url.path) else { return InputStripsDocument() }
            return try JSONDecoder().decode(InputStripsDocument.self, from: Data(contentsOf: url))
        }
    }

    public func save(_ doc: InputStripsDocument) throws {
        try lock.withLock {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(doc).write(to: url, options: .atomic)
        }
    }

    /// Load, change, save.
    @discardableResult
    public func update(_ body: (inout InputStripsDocument) -> Void) throws -> InputStripsDocument {
        var d = try load()
        body(&d)
        try save(d)
        return d
    }
}

import AVFoundation
import AudioToolbox
import Foundation

/// A four-character code (`OSType`) with a readable string form.
public struct FourCharCode: Hashable, Codable, Sendable, CustomStringConvertible {
    public var rawValue: OSType

    public init(_ rawValue: OSType) { self.rawValue = rawValue }

    /// Parse "aufx" (exactly four printable ASCII characters) or "0x61756678" (hex fallback).
    public init?(string s: String) {
        if s.hasPrefix("0x"), let v = UInt32(s.dropFirst(2), radix: 16) { rawValue = v; return }
        let bytes = Array(s.utf8)
        guard bytes.count == 4, bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) else { return nil }
        rawValue = bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    /// "aufx", or "0x…" when a byte is not printable ASCII (so the string always round-trips).
    public var description: String {
        let b = [UInt8(rawValue >> 24 & 0xff), UInt8(rawValue >> 16 & 0xff), UInt8(rawValue >> 8 & 0xff), UInt8(rawValue & 0xff)]
        if b.allSatisfy({ $0 >= 32 && $0 < 127 }), !b.contains(UInt8(ascii: ".")) {
            return String(decoding: b, as: UTF8.self)
        }
        return String(format: "0x%08x", rawValue)
    }

    public init(from decoder: Decoder) throws {
        let s = try decoder.singleValueContainer().decode(String.self)
        guard let v = FourCharCode(string: s) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "bad four-char code \(s)"))
        }
        self = v
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(description)
    }
}

/// The plug-in formats RTHost can host.
public enum PluginFormat: String, Codable, Sendable {
    case audioUnit
    case vst3
}

/// Stable identity of a plug-in for persistence.
///
/// * **Audio Unit**: component type, subtype and manufacturer. These three codes are what `AudioComponentFindNext`
///   matches on and are stable across plugin versions, reinstalls and machines. String form: `"aufx.nbeq.appl"`.
/// * **VST3** (S04): the processor class's 16-byte class ID (``vst3ClassID``, 32 hex digits), which the VST3
///   specification requires to stay the same across versions. String form: `"vst3.<32 hex digits>"`. The
///   four-char-code fields are then `VST3`/0/0 and carry no information.
public struct PluginIdentifier: Hashable, Codable, Sendable, CustomStringConvertible {
    public var type: FourCharCode
    public var subtype: FourCharCode
    public var manufacturer: FourCharCode
    /// VST3 class ID as 32 upper-case hex digits; nil for Audio Units.
    public var vst3ClassID: String? = nil

    /// `'VST3'`, the ``type`` of every VST3 identifier.
    public static let vst3Type: OSType = 0x5653_5433
    /// Prefix of a VST3 ``stringValue``.
    public static let vst3Prefix = "vst3."

    public init(type: OSType, subtype: OSType, manufacturer: OSType) {
        self.type = FourCharCode(type); self.subtype = FourCharCode(subtype); self.manufacturer = FourCharCode(manufacturer)
    }

    /// A VST3 class (nil unless `vst3ClassID` is exactly 32 hex digits).
    public init?(vst3ClassID: String) {
        guard vst3ClassID.utf8.count == 32, vst3ClassID.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 70) || ($0 >= 97 && $0 <= 102) }) else { return nil }
        self.init(type: Self.vst3Type, subtype: 0, manufacturer: 0)
        self.vst3ClassID = vst3ClassID.uppercased()
    }

    /// A VST3 plug-in rather than an Audio Unit.
    public var isVST3: Bool { vst3ClassID != nil }
    public var format: PluginFormat { isVST3 ? .vst3 : .audioUnit }

    public init(_ desc: AudioComponentDescription) {
        self.init(type: desc.componentType, subtype: desc.componentSubType, manufacturer: desc.componentManufacturer)
    }

    /// Parse ``stringValue``.
    public init?(string: String) {
        if string.hasPrefix(Self.vst3Prefix) {
            guard let v = PluginIdentifier(vst3ClassID: String(string.dropFirst(Self.vst3Prefix.count))) else { return nil }
            self = v
            return
        }
        let parts = string.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, let t = FourCharCode(string: parts[0]), let s = FourCharCode(string: parts[1]),
              let m = FourCharCode(string: parts[2]) else { return nil }
        self.init(type: t.rawValue, subtype: s.rawValue, manufacturer: m.rawValue)
    }

    /// `"type.subtype.manufacturer"`, e.g. `"aufx.lmtr.appl"`; `"vst3.<class id>"` for VST3.
    public var stringValue: String {
        if let vst3ClassID { return Self.vst3Prefix + vst3ClassID }
        return "\(type).\(subtype).\(manufacturer)"
    }
    public var description: String { stringValue }

    /// Matching description (flags zero) for instantiation.
    public var componentDescription: AudioComponentDescription {
        AudioComponentDescription(componentType: type.rawValue, componentSubType: subtype.rawValue,
                                  componentManufacturer: manufacturer.rawValue, componentFlags: 0, componentFlagsMask: 0)
    }

    /// Apple's built-in units (manufacturer `appl`).
    public var isApple: Bool { manufacturer.rawValue == kAudioUnitManufacturer_Apple }
    /// `aufx` or `aumf` (VST3 identifiers only ever name effect classes).
    public var isEffect: Bool {
        isVST3 || type.rawValue == kAudioUnitType_Effect || type.rawValue == kAudioUnitType_MusicEffect
    }

    /// Apple built-in effects used by tests and as safe defaults.
    public enum Apple {
        public static let nBandEQ = PluginIdentifier(type: kAudioUnitType_Effect, subtype: kAudioUnitSubType_NBandEQ, manufacturer: kAudioUnitManufacturer_Apple)
        public static let peakLimiter = PluginIdentifier(type: kAudioUnitType_Effect, subtype: kAudioUnitSubType_PeakLimiter, manufacturer: kAudioUnitManufacturer_Apple)
        public static let delay = PluginIdentifier(type: kAudioUnitType_Effect, subtype: kAudioUnitSubType_Delay, manufacturer: kAudioUnitManufacturer_Apple)
        public static let sampleDelay = PluginIdentifier(type: kAudioUnitType_Effect, subtype: kAudioUnitSubType_SampleDelay, manufacturer: kAudioUnitManufacturer_Apple)
        public static let dynamicsProcessor = PluginIdentifier(type: kAudioUnitType_Effect, subtype: kAudioUnitSubType_DynamicsProcessor, manufacturer: kAudioUnitManufacturer_Apple)
        public static let highPass = PluginIdentifier(type: kAudioUnitType_Effect, subtype: kAudioUnitSubType_HighPassFilter, manufacturer: kAudioUnitManufacturer_Apple)
        public static let lowPass = PluginIdentifier(type: kAudioUnitType_Effect, subtype: kAudioUnitSubType_LowPassFilter, manufacturer: kAudioUnitManufacturer_Apple)
        public static let graphicEQ = PluginIdentifier(type: kAudioUnitType_Effect, subtype: kAudioUnitSubType_GraphicEQ, manufacturer: kAudioUnitManufacturer_Apple)
    }
}

/// Metadata of one installed effect plug-in. Audio Units: obtained without instantiating the plugin. VST3: read by
/// the crash-isolated scan helper (see ``VST3Catalogue``); the AU-specific flags are then fixed values.
public struct PluginDescriptor: Hashable, Codable, Sendable, Identifiable {
    public var identifier: PluginIdentifier
    public var id: String { identifier.stringValue }
    /// Plugin name without the manufacturer prefix, e.g. "AUNBandEQ".
    public var name: String
    /// e.g. "Apple".
    public var manufacturerName: String
    /// Packed version (`0xMMMMmmbb`); see ``versionString``.
    public var version: UInt32
    /// Raw component flags (`kAudioComponentFlag_*`).
    public var componentFlags: UInt32
    /// AUv3 (app extension) rather than a v2 component bundle.
    public var isV3: Bool
    /// The component declares it can be loaded into a sandboxed host (`kAudioComponentFlag_SandboxSafe` / v3).
    public var isSandboxSafe: Bool
    /// Can run in our process. v2 components: yes. v3: only with `kAudioComponentFlag_CanLoadInProcess`.
    public var canLoadInProcess: Bool
    /// Can run out of process (in Apple's AU hosting service, crash-isolated). v3: always; v2: macOS 11+
    /// supports `.loadOutOfProcess` for every component (per Apple's WWDC20 notes; unverified per plugin).
    public var canLoadOutOfProcess: Bool
    /// The component reports a custom view (from `AVAudioUnitComponent.hasCustomView`).
    public var hasCustomView: Bool
    /// Tag names (Apple: "EQ", "Dynamics", …).
    public var tags: [String]
    /// `"Effect"` or `"Music Effect"` etc. (type name from the component manager); `"VST3 Effect"` for VST3.
    public var typeName: String
    /// VST3 only: the `.vst3` bundle the class was found in.
    public var bundlePath: String? = nil

    public var format: PluginFormat { identifier.format }

    /// "1.6.0".
    public var versionString: String { "\(version >> 16).\((version >> 8) & 0xff).\(version & 0xff)" }

    public init(identifier: PluginIdentifier, name: String, manufacturerName: String, version: UInt32,
                componentFlags: UInt32, isV3: Bool, isSandboxSafe: Bool, canLoadInProcess: Bool,
                canLoadOutOfProcess: Bool, hasCustomView: Bool, tags: [String], typeName: String,
                bundlePath: String? = nil) {
        self.identifier = identifier; self.name = name; self.manufacturerName = manufacturerName
        self.version = version; self.componentFlags = componentFlags; self.isV3 = isV3
        self.isSandboxSafe = isSandboxSafe; self.canLoadInProcess = canLoadInProcess
        self.canLoadOutOfProcess = canLoadOutOfProcess; self.hasCustomView = hasCustomView; self.tags = tags
        self.typeName = typeName
        self.bundlePath = bundlePath
    }
}

/// Lists installed effect Audio Units (types `aufx` and `aumf`, AUv2 and AUv3) from component metadata only.
///
/// Scanning never instantiates a plugin, so third-party code is not run and no licence dialogs can appear.
/// Instruments (`aumu`), generators (`augn`), mixers, converters and output units are excluded by type.
///
/// Results are cached in memory (and optionally on disk at ``cacheURL``) and invalidated automatically when
/// the component registry changes (`AVAudioUnitComponentManagerRegistrationsChangedNotification`).
public final class PluginCatalogue: @unchecked Sendable {
    /// Component types scanned.
    public static let effectTypes: [OSType] = [kAudioUnitType_Effect, kAudioUnitType_MusicEffect]

    /// Shared catalogue without a disk cache.
    public static let shared = PluginCatalogue()

    /// Optional JSON cache file (loaded by ``loadCachedOrScan()``; written after each scan).
    public let cacheURL: URL?
    private let lock = NSLock()
    private var cached: [PluginDescriptor]?
    private var observer: NSObjectProtocol?

    public init(cacheURL: URL? = nil) {
        self.cacheURL = cacheURL
        observer = NotificationCenter.default.addObserver(
            forName: AVAudioUnitComponentManager.registrationsChangedNotification,
            object: nil, queue: nil) { [weak self] _ in self?.invalidate() }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    /// Default on-disk cache location: `~/Library/Caches/Roomtone/PluginCatalogue.json`.
    public static var defaultCacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Roomtone", isDirectory: true).appendingPathComponent("PluginCatalogue.json")
    }

    /// Drop the in-memory cache (the next ``plugins()`` rescans).
    public func invalidate() { lock.withLock { cached = nil } }

    /// All effect plugins, sorted by manufacturer then name. Uses the cache when valid.
    public func plugins() -> [PluginDescriptor] {
        if let c = lock.withLock({ cached }) { return c }
        let list = Self.scan()
        lock.withLock { cached = list }
        if let url = cacheURL { try? Self.write(list, to: url) }
        return list
    }

    /// Use the disk cache if present (fast app launch), otherwise scan. Call ``plugins()`` later for fresh data.
    public func loadCachedOrScan() -> [PluginDescriptor] {
        if let c = lock.withLock({ cached }) { return c }
        if let url = cacheURL, let data = try? Data(contentsOf: url),
           let list = try? JSONDecoder().decode([PluginDescriptor].self, from: data) {
            lock.withLock { cached = list }
            return list
        }
        return plugins()
    }

    /// Force a rescan.
    public func rescan() -> [PluginDescriptor] { invalidate(); return plugins() }

    /// Look up one plugin by identifier (nil when not installed).
    public func descriptor(for id: PluginIdentifier) -> PluginDescriptor? { plugins().first { $0.identifier == id } }

    /// Only Apple's built-in effects.
    public func applePlugins() -> [PluginDescriptor] { plugins().filter { $0.identifier.isApple } }

    /// Scan the component registry (metadata only).
    public static func scan() -> [PluginDescriptor] {
        let mgr = AVAudioUnitComponentManager.shared()
        var out: [PluginDescriptor] = []
        var seen = Set<PluginIdentifier>()
        for type in effectTypes {
            let match = AudioComponentDescription(componentType: type, componentSubType: 0, componentManufacturer: 0,
                                                  componentFlags: 0, componentFlagsMask: 0)
            for c in mgr.components(matching: match) {
                let d = descriptor(from: c)
                guard d.identifier.isEffect, seen.insert(d.identifier).inserted else { continue }
                out.append(d)
            }
        }
        return out.sorted { ($0.manufacturerName.lowercased(), $0.name.lowercased()) < ($1.manufacturerName.lowercased(), $1.name.lowercased()) }
    }

    static func descriptor(from c: AVAudioUnitComponent) -> PluginDescriptor {
        let desc = c.audioComponentDescription
        let flags = desc.componentFlags
        let isV3 = flags & AudioComponentFlags.isV3AudioUnit.rawValue != 0
        let inProc = !isV3 || (flags & AudioComponentFlags.canLoadInProcess.rawValue != 0)
        return PluginDescriptor(
            identifier: PluginIdentifier(desc), name: c.name, manufacturerName: c.manufacturerName,
            version: UInt32(truncatingIfNeeded: c.version), componentFlags: flags, isV3: isV3,
            isSandboxSafe: c.isSandboxSafe || isV3, canLoadInProcess: inProc, canLoadOutOfProcess: true,
            hasCustomView: c.hasCustomView, tags: c.allTagNames, typeName: c.typeName)
    }

    static func write(_ list: [PluginDescriptor], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(list).write(to: url, options: .atomic)
    }
}

import Foundation
import RTProfile

/// Persisted form of a ``PluginChain``, stored as one `PluginChainEntry` in `Profile.pluginChain`.
///
/// Entry key: `"au.chain.<role>"` (e.g. `"au.chain.output.postEQ"`, `"au.chain.input"`, `"au.chain.sidetone"`).
/// Payload (JSON, schema version 1):
///
/// ```json
/// { "schemaVersion": 1, "role": "output.postEQ", "channelCount": 2,
///   "slots": [ { "id": "UUID", "plugin": "aufx.lmtr.appl", "name": "AUPeakLimiter", "manufacturer": "Apple",
///                "version": 65536, "bypassed": false, "mix": 1,
///                "stateEncoding": "plist-binary-base64", "state": "YnBsaXN0MDDU…" } ] }
/// ```
///
/// * `plugin` is ``PluginIdentifier/stringValue``: for Audio Units type.subtype.manufacturer four-char codes (`0x…`
///   hex when a code is not printable); for VST3 (S04) `"vst3."` + the 32-hex-digit class ID. A build without VST3
///   hosting cannot parse the latter and keeps such a slot as an unavailable placeholder with its state.
/// * `state` is base64. `stateEncoding` says what is inside: `"plist-binary-base64"` (Audio Units: the unit's
///   `fullState` dictionary as a binary property list) or `"vst3-base64"` (VST3: `"RTV3"`, version, then the
///   length-prefixed IComponent and IEditController states; see docs/host.md). It is optional (a unit without
///   state, or a slot saved before the unit loaded).
/// * Unknown keys are ignored on read; a newer `schemaVersion` is read best-effort.
/// * Missing plugin on restore: the slot is kept as unavailable with its `state` blob intact, so saving the profile
///   again does not lose the user's settings; it is skipped in the audio path.
public struct PluginChainState: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    /// Prefix of `PluginChainEntry.key` values written by RTHost.
    public static let keyPrefix = "au.chain."

    /// Well-known roles.
    public enum Role {
        public static let outputPreEQ = "output.preEQ"
        public static let outputPostEQ = "output.postEQ"
        public static let input = "input"
        public static let sidetone = "sidetone"
        /// Role for an output insert position.
        public static func output(_ p: InsertPosition) -> String { p == .preEQ ? outputPreEQ : outputPostEQ }
    }

    public struct Slot: Codable, Equatable, Sendable {
        public var id: UUID
        /// ``PluginIdentifier/stringValue``.
        public var plugin: String
        public var name: String
        public var manufacturer: String
        /// Packed version of the plugin that wrote the state (informational).
        public var version: UInt32?
        public var bypassed: Bool
        public var mix: Float
        /// `"plist-binary-base64"` (Audio Units) or `"vst3-base64"` (VST3); see ``stateEncoding(forPlugin:)``.
        public var stateEncoding: String?
        /// Base64 of the state blob (binary plist of `fullState`, or the VST3 state container).
        public var state: String?

        /// The `stateEncoding` value for a plug-in identifier string.
        public static func stateEncoding(forPlugin plugin: String) -> String {
            plugin.hasPrefix(PluginIdentifier.vst3Prefix) ? "vst3-base64" : "plist-binary-base64"
        }

        public init(id: UUID, plugin: String, name: String, manufacturer: String, version: UInt32?, bypassed: Bool,
                    mix: Float, stateEncoding: String?, state: String?) {
            self.id = id; self.plugin = plugin; self.name = name; self.manufacturer = manufacturer; self.version = version
            self.bypassed = bypassed; self.mix = mix; self.stateEncoding = stateEncoding; self.state = state
        }

        /// Decoded state blob.
        public var stateData: Data? { state.flatMap { Data(base64Encoded: $0) } }
    }

    public var schemaVersion: Int
    public var role: String
    public var channelCount: Int?
    public var slots: [Slot]

    public init(role: String, channelCount: Int? = nil, slots: [Slot] = []) {
        schemaVersion = Self.currentSchemaVersion
        self.role = role; self.channelCount = channelCount; self.slots = slots
    }

    /// `PluginChainEntry.key` for this chain.
    public var entryKey: String { Self.keyPrefix + role }

    /// Wrap as a profile entry.
    public func entry() throws -> PluginChainEntry { try PluginChainEntry(key: entryKey, encoding: self) }

    /// Decode from a profile entry (nil when the key is not an RTHost chain).
    public init?(entry: PluginChainEntry) throws {
        guard entry.key.hasPrefix(Self.keyPrefix) else { return nil }
        self = try entry.decode(as: PluginChainState.self)
    }
}

extension Profile {
    /// The persisted chain for `role`, if any.
    public func pluginChainState(role: String) throws -> PluginChainState? {
        guard let e = pluginChain.first(where: { $0.key == PluginChainState.keyPrefix + role }) else { return nil }
        return try PluginChainState(entry: e)
    }

    /// Insert or replace the chain entry for `state.role` (other entries are kept, order preserved).
    public mutating func setPluginChainState(_ state: PluginChainState) throws {
        let e = try state.entry()
        if let i = pluginChain.firstIndex(where: { $0.key == e.key }) { pluginChain[i] = e } else { pluginChain.append(e) }
    }

    /// Remove the chain entry for `role`.
    public mutating func removePluginChainState(role: String) {
        pluginChain.removeAll { $0.key == PluginChainState.keyPrefix + role }
    }
}

/// Result of restoring a chain from persisted state.
public struct PluginChainRestoreReport: Sendable {
    /// Slots that could not be loaded (kept as unavailable placeholders), with the reason.
    public var unavailable: [(slotID: UUID, plugin: String, reason: String)]
    /// Slots whose state blob could not be applied (the unit loaded with defaults).
    public var stateErrors: [(slotID: UUID, plugin: String, reason: String)]
    public var isComplete: Bool { unavailable.isEmpty && stateErrors.isEmpty }
}

extension PluginChain {
    /// Snapshot the chain (unit `fullState`s, bypass, mix) for persistence.
    public func state(role: String) throws -> PluginChainState {
        let catalogue = PluginCatalogue.shared
        let slotStates = try slots.map { s -> PluginChainState.Slot in
            let data = try s.stateData()
            return PluginChainState.Slot(
                id: s.id, plugin: s.identifier.stringValue, name: s.name, manufacturer: s.manufacturerName,
                version: !s.isAvailable ? nil : (s.vst3?.descriptor.version ?? catalogue.descriptor(for: s.identifier)?.version),
                bypassed: s.isBypassed, mix: s.mix,
                stateEncoding: data == nil ? nil : PluginChainState.Slot.stateEncoding(forPlugin: s.identifier.stringValue),
                state: data?.base64EncodedString())
        }
        return PluginChainState(role: role, channelCount: format.channelCount, slots: slotStates)
    }

    /// Rebuild a chain from persisted state. Never throws for missing plugins: those become unavailable slots that
    /// keep their state blob (see ``PluginChainRestoreReport``).
    public static func restore(_ state: PluginChainState, policy: PluginLoadingPolicy = .default,
                               format: InsertFormat, maxFrames: Int = 1024,
                               maxChannels: Int = 8) async -> (PluginChain, PluginChainRestoreReport) {
        let chain = PluginChain(format: format, maxFrames: maxFrames, maxChannels: max(maxChannels, format.channelCount),
                                loadingPolicy: policy)
        var report = PluginChainRestoreReport(unavailable: [], stateErrors: [])
        var slots: [PluginSlot] = []
        for s in state.slots {
            let blob = s.stateData
            guard let id = PluginIdentifier(string: s.plugin) else {
                let reason = "unparseable plugin identifier"
                report.unavailable.append((s.id, s.plugin, reason))
                slots.append(.unavailable(PluginIdentifier(type: 0, subtype: 0, manufacturer: 0), name: s.name,
                                          manufacturerName: s.manufacturer, reason: reason, state: blob, slotID: s.id))
                continue
            }
            do {
                let slot = try await PluginSlot.load(id, policy: policy, slotID: s.id)
                if let blob {
                    do { try slot.restore(stateData: blob) }
                    catch { report.stateErrors.append((s.id, s.plugin, "\(error)")) }
                }
                slot.isBypassed = s.bypassed
                slot.mix = s.mix
                slots.append(slot)
            } catch {
                let reason = "\(error)"
                report.unavailable.append((s.id, s.plugin, reason))
                let ph = PluginSlot.unavailable(id, name: s.name, manufacturerName: s.manufacturer, reason: reason,
                                                state: blob, slotID: s.id)
                ph.isBypassed = s.bypassed
                ph.mix = s.mix
                slots.append(ph)
            }
        }
        chain.replaceAll(with: slots)
        return (chain, report)
    }

    /// Blocking ``restore(_:policy:format:maxFrames:maxChannels:)`` (not on an app's main thread).
    public static func restoreSync(_ state: PluginChainState, policy: PluginLoadingPolicy = .default,
                                   format: InsertFormat, maxFrames: Int = 1024) -> (PluginChain, PluginChainRestoreReport) {
        let box = ResultBox<(PluginChain, PluginChainRestoreReport)>()
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            box.result = .success(await restore(state, policy: policy, format: format, maxFrames: maxFrames))
            sem.signal()
        }
        sem.wait()
        return try! box.result!.get()
    }
}

import AVFoundation
import AudioToolbox
import Foundation

/// Errors from the plugin host.
public enum PluginHostError: Error, Equatable, Sendable, CustomStringConvertible {
    /// No installed component matches the identifier.
    case pluginNotInstalled(PluginIdentifier)
    /// `AUAudioUnit.instantiate` failed (status / message).
    case instantiationFailed(PluginIdentifier, String)
    /// The loading policy refuses this combination (e.g. third-party in-process without consent).
    case loadingRefused(PluginIdentifier, String)
    /// Instantiation took longer than the timeout.
    case instantiationTimedOut(PluginIdentifier)
    /// The unit rejected the channel count / sample rate.
    case formatNotSupported(PluginIdentifier, channels: Int, sampleRate: Double, String)
    /// `allocateRenderResources` failed.
    case renderResourcesFailed(PluginIdentifier, String)
    /// The slot has no live unit (plugin missing).
    case slotUnavailable(PluginIdentifier)
    /// Unknown parameter address.
    case unknownParameter(UInt64)
    /// Preset not found / state could not be applied.
    case presetFailed(String)
    /// The state blob is not a property-list dictionary.
    case invalidState(String)
    /// Index out of range in a chain edit.
    case invalidIndex(Int)
    /// Unsupported insert format.
    case invalidFormat(String)
    /// The slot is already in the chain (one slot object can only sit at one position).
    case duplicateSlot(UUID)

    public var description: String {
        switch self {
        case let .pluginNotInstalled(id): return "Plugin \(id) is not installed"
        case let .instantiationFailed(id, m): return "Could not load \(id): \(m)"
        case let .loadingRefused(id, m): return "Refused to load \(id): \(m)"
        case let .instantiationTimedOut(id): return "Loading \(id) timed out"
        case let .formatNotSupported(id, ch, sr, m): return "\(id) does not support \(ch) ch @ \(sr) Hz: \(m)"
        case let .renderResourcesFailed(id, m): return "\(id) could not allocate render resources: \(m)"
        case let .slotUnavailable(id): return "\(id) is not available (plugin missing)"
        case let .unknownParameter(a): return "Unknown parameter address \(a)"
        case let .presetFailed(m): return "Preset failed: \(m)"
        case let .invalidState(m): return "Invalid plugin state: \(m)"
        case let .invalidIndex(i): return "Invalid slot index \(i)"
        case let .invalidFormat(m): return "Invalid format: \(m)"
        case let .duplicateSlot(id): return "Slot \(id) is already in the chain"
        }
    }
}

/// Where plugin code runs.
///
/// Out-of-process units run in Apple's AU hosting service: a crashing or misbehaving plugin cannot take the
/// host (and with it the user's audio) down, at the cost of an IPC hop per render cycle and some CPU.
public enum PluginLoadingPolicy: Sendable, Equatable {
    /// Apple's built-in units in process (trusted, cheapest); everything else out of process.
    /// With `fallbackToInProcess`, a third-party unit that fails to load out of process is retried in process.
    case automatic(fallbackToInProcess: Bool)
    /// Everything out of process, optionally falling back to in-process loading.
    case outOfProcess(fallbackToInProcess: Bool)
    /// Everything in process (fastest; a plugin crash crashes the host).
    case inProcess

    /// Product default: Apple in process, third-party out of process, no silent in-process fallback.
    public static let `default` = PluginLoadingPolicy.automatic(fallbackToInProcess: false)

    /// Ordered list of attempts (`true` = out of process) for a plugin.
    public func attempts(for id: PluginIdentifier) -> [Bool] {
        switch self {
        case .inProcess: return [false]
        case let .outOfProcess(fb): return fb ? [true, false] : [true]
        case let .automatic(fb): return id.isApple ? [false] : (fb ? [true, false] : [true])
        }
    }
}

/// Description of one AU parameter (snapshot).
public struct PluginParameterInfo: Sendable, Equatable, Identifiable {
    public var address: UInt64
    public var id: UInt64 { address }
    /// Stable string identifier inside the plugin.
    public var identifier: String
    public var displayName: String
    /// Dotted key path in the parameter tree, e.g. "band0.gain".
    public var keyPath: String
    public var minValue: Float
    public var maxValue: Float
    public var value: Float
    /// `AudioUnitParameterUnit` raw value.
    public var unit: UInt32
    public var unitName: String?
    /// Indexed parameters: names for each integer value.
    public var valueStrings: [String]?
    public var isWritable: Bool
    public var isReadable: Bool
}

/// A factory or user preset.
public struct PluginPresetInfo: Sendable, Equatable, Hashable {
    /// Factory presets ≥ 0, user presets < 0 (AU convention).
    public var number: Int
    public var name: String
    public var isUserPreset: Bool { number < 0 }
}

/// Mutable controls the audio thread reads every cycle (word-sized stores; no lock needed).
struct SlotControls {
    var bypass: Bool = false
    var mix: Float = 1
}

/// Per-slot audio-thread state that survives program swaps (bypass ramp, dry delay line).
struct SlotRT {
    var bypassRamp: Float = 0      // 0 = processing, 1 = bypassed
    var lastMix: Float = 1
    var ringLength: Int = 0        // power of two (0 = no ring)
    var ringPos: Int = 0
    var delay: Int = 0             // dry-path delay = slot latency in frames
    var renderErrors: Int = 0
    var lastStatus: Int32 = 0
}

/// One plugin position in a ``PluginChain``: an instantiated `AUAudioUnit` or VST3 effect (or a placeholder when
/// the plugin is missing), its bypass and wet/dry controls, parameters, presets and full state.
///
/// Control methods are thread-safe but not realtime-safe; never call them from the audio thread.
public final class PluginSlot: @unchecked Sendable, Identifiable {

    /// Whether the slot has a live unit.
    public enum Availability: Sendable, Equatable {
        case available(outOfProcess: Bool)
        /// The plugin is not installed / failed to load. The saved state is kept so it survives re-saving.
        case unavailable(reason: String)
    }

    /// Slot identity (stable while the chain lives; persisted).
    public let id: UUID
    public let identifier: PluginIdentifier
    /// Display name (descriptor name, or the persisted name when missing).
    public let name: String
    public let manufacturerName: String
    public private(set) var availability: Availability
    /// The hosted unit (nil when unavailable). Exposed for advanced use (e.g. a custom UI); don't change its
    /// formats or render resources behind the chain's back.
    public let audioUnit: AUAudioUnit?
    /// The hosted VST3 effect (S04; nil for Audio Units and unavailable slots).
    let vst3: VST3Instance?
    /// The plug-in format of this slot.
    public var format: PluginFormat { identifier.format }

    let controls: UnsafeMutablePointer<SlotControls>
    let rt: UnsafeMutablePointer<SlotRT>
    /// Dry ring: [channel][ringLength].
    private(set) var ring: UnsafeMutablePointer<Float>?
    private(set) var ringChannels = 0
    private let lock = NSLock()
    /// State blob kept for unavailable slots (and as the last-restored state).
    private var preservedState: Data?
    private(set) var preparedFormat: InsertFormat?
    private(set) var formatError: String?
    /// Retained raw render block (valid while prepared).
    private(set) var renderBlock: Unmanaged<AnyObject>?

    init(id: UUID, identifier: PluginIdentifier, name: String, manufacturerName: String, audioUnit: AUAudioUnit?,
         vst3: VST3Instance? = nil, availability: Availability, preservedState: Data? = nil) {
        self.id = id
        self.identifier = identifier
        self.name = name
        self.manufacturerName = manufacturerName
        self.audioUnit = audioUnit
        self.vst3 = vst3
        self.availability = availability
        self.preservedState = preservedState
        controls = .allocate(capacity: 1); controls.initialize(to: SlotControls())
        rt = .allocate(capacity: 1); rt.initialize(to: SlotRT())
    }

    deinit {
        renderBlock?.release()
        if let audioUnit, audioUnit.renderResourcesAllocated { audioUnit.deallocateRenderResources() }
        ring?.deallocate()
        controls.deallocate()
        rt.deallocate()
    }

    // MARK: Instantiation

    /// Load a plugin. Completion of `AUAudioUnit.instantiate` arrives on an arbitrary thread.
    /// - Parameters:
    ///   - policy: in/out-of-process rules (see ``PluginLoadingPolicy``).
    ///   - timeout: per attempt.
    public static func load(_ identifier: PluginIdentifier, policy: PluginLoadingPolicy = .default,
                            timeout: TimeInterval = 10, slotID: UUID = UUID()) async throws -> PluginSlot {
        if identifier.isVST3 { return try await loadVST3(identifier, catalogue: .shared, slotID: slotID) }
        let comp = AVAudioUnitComponentManager.shared().components(matching: identifier.componentDescription).first
        guard let comp else { throw PluginHostError.pluginNotInstalled(identifier) }
        var lastError: PluginHostError = .instantiationFailed(identifier, "no attempt")
        for oop in policy.attempts(for: identifier) {
            do {
                let au = try await instantiate(identifier, outOfProcess: oop, timeout: timeout)
                return PluginSlot(id: slotID, identifier: identifier, name: comp.name, manufacturerName: comp.manufacturerName,
                                  audioUnit: au, availability: .available(outOfProcess: oop))
            } catch let e as PluginHostError {
                lastError = e
            }
        }
        throw lastError
    }

    /// Blocking variant of ``load(_:policy:timeout:slotID:)`` for non-async callers. Do not call on the main
    /// thread of an app (instantiation of some v3 units completes on the main queue).
    public static func loadSync(_ identifier: PluginIdentifier, policy: PluginLoadingPolicy = .default,
                                timeout: TimeInterval = 10, slotID: UUID = UUID()) throws -> PluginSlot {
        let box = ResultBox<PluginSlot>()
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            do { box.result = .success(try await load(identifier, policy: policy, timeout: timeout, slotID: slotID)) }
            catch { box.result = .failure(error) }
            sem.signal()
        }
        sem.wait()
        return try box.result!.get()
    }

    /// A placeholder for a plugin that could not be loaded; keeps `state` for re-saving.
    public static func unavailable(_ identifier: PluginIdentifier, name: String, manufacturerName: String = "",
                                   reason: String, state: Data?, slotID: UUID = UUID()) -> PluginSlot {
        PluginSlot(id: slotID, identifier: identifier, name: name, manufacturerName: manufacturerName, audioUnit: nil,
                   availability: .unavailable(reason: reason), preservedState: state)
    }

    private static func instantiate(_ id: PluginIdentifier, outOfProcess: Bool, timeout: TimeInterval) async throws -> AUAudioUnit {
        let options: AudioComponentInstantiationOptions = outOfProcess ? .loadOutOfProcess : .loadInProcess
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<AUAudioUnit, Error>) in
            let once = OnceFlag()
            AUAudioUnit.instantiate(with: id.componentDescription, options: options) { au, err in
                guard once.claim() else { return }
                if let au { cont.resume(returning: au) }
                else { cont.resume(throwing: PluginHostError.instantiationFailed(id, err.map { "\($0)" } ?? "unknown error")) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                guard once.claim() else { return }
                cont.resume(throwing: PluginHostError.instantiationTimedOut(id))
            }
        }
    }

    // MARK: Controls

    /// Host-side bypass (bit-transparent, latency-free dry path; ramped over ~10 ms; the unit stops rendering
    /// once fully bypassed). Takes effect on the next audio cycle without a program swap.
    public var isBypassed: Bool {
        get { controls.pointee.bypass }
        set { controls.pointee.bypass = newValue }
    }

    /// Wet/dry mix 0…1 (1 = fully processed, the default). The dry path is delayed by the unit's latency so the
    /// blend does not comb-filter (up to the ring capacity; see docs/host.md).
    public var mix: Float {
        get { controls.pointee.mix }
        set { controls.pointee.mix = min(1, max(0, newValue.isFinite ? newValue : 1)) }
    }

    /// True when the slot has a live unit.
    public var isAvailable: Bool { if case .available = availability { return true } else { return false } }

    /// Unit latency in seconds (0 when unavailable).
    public var latencySeconds: Double { vst3?.latencySeconds ?? audioUnit?.latency ?? 0 }
    /// Unit tail in seconds (reverb/delay ring-out; 0 when unavailable).
    public var tailSeconds: Double { vst3?.tailSeconds ?? audioUnit?.tailTime ?? 0 }
    /// Latency in frames at `sampleRate`.
    public func latencyFrames(sampleRate: Double) -> Int { Int((latencySeconds * sampleRate).rounded()) }

    /// Why the last ``PluginChain/prepare(format:maxFrames:)`` could not configure this slot (nil = fine).
    public var lastFormatError: String? { lock.withLock { formatError } }

    /// Render errors counted by the audio thread (the slot passes audio through on error).
    public var renderErrorCount: Int { rt.pointee.renderErrors }

    // MARK: Parameters

    /// Snapshot of every parameter in the tree (empty when unavailable or the unit has none).
    public func parameters() -> [PluginParameterInfo] {
        if let vst3 { return vst3.parameters() }
        return (audioUnit?.parameterTree?.allParameters ?? []).map(Self.info)
    }

    static func info(_ p: AUParameter) -> PluginParameterInfo {
        PluginParameterInfo(address: p.address, identifier: p.identifier, displayName: p.displayName, keyPath: p.keyPath,
                            minValue: p.minValue, maxValue: p.maxValue, value: p.value, unit: p.unit.rawValue,
                            unitName: p.unitName, valueStrings: p.valueStrings,
                            isWritable: p.flags.contains(.flag_IsWritable), isReadable: p.flags.contains(.flag_IsReadable))
    }

    /// Current value of a parameter.
    public func value(of address: UInt64) throws -> Float {
        if let vst3 { return try vst3.value(of: address) }
        guard let p = audioUnit?.parameterTree?.parameter(withAddress: address) else { throw PluginHostError.unknownParameter(address) }
        return p.value
    }

    /// Set a parameter (thread-safe per the AU contract; the unit ramps/applies it on its render thread).
    public func setValue(_ value: Float, for address: UInt64) throws {
        if let vst3 { return try vst3.setValue(value, for: address) }
        guard let p = audioUnit?.parameterTree?.parameter(withAddress: address) else { throw PluginHostError.unknownParameter(address) }
        p.value = min(p.maxValue, max(p.minValue, value))
    }

    /// Observe parameter changes (from the plugin UI, automation or presets). The handler runs on an arbitrary
    /// thread. Keep the returned token; it unregisters on ``ParameterObservation/cancel()`` or deinit.
    public func observeParameters(_ handler: @escaping @Sendable (UInt64, Float) -> Void) -> ParameterObservation? {
        if let vst3 {
            let token = vst3.addObserver(handler)
            return ParameterObservation(cancel: { [weak vst3] in vst3?.removeObserver(token) })
        }
        guard let tree = audioUnit?.parameterTree else { return nil }
        let token = tree.token(byAddingParameterObserver: { address, value in handler(address, value) })
        return ParameterObservation(tree: tree, token: token)
    }

    // MARK: Presets

    /// Factory presets published by the unit.
    public var factoryPresets: [PluginPresetInfo] {
        (audioUnit?.factoryPresets ?? []).map { PluginPresetInfo(number: $0.number, name: $0.name) }
    }

    /// User presets (AU-managed, stored by the system per plugin) when the unit supports them.
    public var userPresets: [PluginPresetInfo] {
        guard let au = audioUnit, au.supportsUserPresets else { return [] }
        return au.userPresets.map { PluginPresetInfo(number: $0.number, name: $0.name) }
    }

    /// The preset last selected (nil = none / edited).
    public var currentPreset: PluginPresetInfo? {
        audioUnit?.currentPreset.map { PluginPresetInfo(number: $0.number, name: $0.name) }
    }

    /// Load a factory or user preset.
    public func select(preset: PluginPresetInfo) throws {
        guard let au = audioUnit else { throw PluginHostError.slotUnavailable(identifier) }
        let list = preset.isUserPreset ? au.userPresets : (au.factoryPresets ?? [])
        guard let p = list.first(where: { $0.number == preset.number }) else { throw PluginHostError.presetFailed("no preset \(preset.number)") }
        au.currentPreset = p
    }

    /// Save the current state as a user preset (unit must support user presets).
    @discardableResult
    public func saveUserPreset(named name: String) throws -> PluginPresetInfo {
        guard let au = audioUnit else { throw PluginHostError.slotUnavailable(identifier) }
        guard au.supportsUserPresets else { throw PluginHostError.presetFailed("\(identifier) has no user presets") }
        let used = Set(au.userPresets.map(\.number))
        var n = -1
        while used.contains(n) { n -= 1 }
        let p = AUAudioUnitPreset()
        p.name = name; p.number = n
        do { try au.saveUserPreset(p) } catch { throw PluginHostError.presetFailed("\(error)") }
        return PluginPresetInfo(number: n, name: name)
    }

    // MARK: Full state

    /// The unit's complete state (`fullState`, all parameters + plugin-private data) as a binary property list.
    /// For an unavailable slot this is the preserved blob from the profile.
    public func stateData() throws -> Data? {
        if let vst3 { return try vst3.stateData() }
        guard let au = audioUnit else { return lock.withLock { preservedState } }
        guard let dict = au.fullState else { return nil }
        do { return try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0) }
        catch { throw PluginHostError.invalidState("fullState is not a property list: \(error)") }
    }

    /// Restore a blob produced by ``stateData()``. Unavailable slots just keep it.
    public func restore(stateData data: Data) throws {
        if let vst3 {
            try vst3.restore(data)
            lock.withLock { preservedState = data }
            return
        }
        guard let au = audioUnit else { lock.withLock { preservedState = data }; return }
        let obj: Any
        do { obj = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) }
        catch { throw PluginHostError.invalidState("\(error)") }
        guard let dict = obj as? [String: Any] else { throw PluginHostError.invalidState("not a dictionary") }
        au.fullState = dict
        lock.withLock { preservedState = data }
    }

    // MARK: Render preparation (control thread; the chain guarantees the audio thread is not using this slot's
    // render resources while it runs)

    /// Configure the unit for `format`, allocate render resources and the dry ring, fetch the raw render block.
    func prepare(format: InsertFormat, maxFrames: Int) {
        lock.lock(); defer { lock.unlock() }
        renderBlock?.release(); renderBlock = nil
        preparedFormat = nil
        formatError = nil
        if let vst3 {
            do { try vst3.prepare(format: format, maxFrames: maxFrames) } catch {
                formatError = "\(PluginHostError.formatNotSupported(identifier, channels: format.channelCount, sampleRate: format.sampleRate, VST3Instance.describe(error)))"
                return
            }
            allocateRing(latencyFrames: vst3.latencyFrames, format: format, maxFrames: maxFrames)
            preparedFormat = format
            return
        }
        guard let au = audioUnit else { formatError = "unavailable"; return }
        if au.renderResourcesAllocated { au.deallocateRenderResources() }
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate,
                                      channels: AVAudioChannelCount(format.channelCount)) else {
            formatError = "bad format"; return
        }
        do {
            if au.inputBusses.count > 0 {
                try au.inputBusses[0].setFormat(fmt)
                au.inputBusses[0].isEnabled = true     // v2-bridged units start with the input disabled (-10876)
            }
            try au.outputBusses[0].setFormat(fmt)
            au.outputBusses[0].isEnabled = true
            au.maximumFramesToRender = AUAudioFrameCount(maxFrames)
            try au.allocateRenderResources()
        } catch {
            formatError = "\(PluginHostError.formatNotSupported(identifier, channels: format.channelCount, sampleRate: format.sampleRate, "\(error)"))"
            return
        }
        renderBlock = BlockABI.retainedRenderBlock(of: au)
        guard renderBlock != nil else { formatError = "no render block"; return }
        allocateRing(latencyFrames: max(0, Int((au.latency * format.sampleRate).rounded())), format: format, maxFrames: maxFrames)
        preparedFormat = format
    }

    /// Dry ring for latency-compensated wet/dry, and fresh audio-thread state.
    private func allocateRing(latencyFrames lat: Int, format: InsertFormat, maxFrames: Int) {
        var len = 1
        while len < lat + maxFrames + 1 { len <<= 1 }
        if ring == nil || ringChannels != format.channelCount || rt.pointee.ringLength != len {
            ring?.deallocate()
            ring = .allocate(capacity: len * format.channelCount)
            ringChannels = format.channelCount
        }
        ring!.initialize(repeating: 0, count: len * format.channelCount)
        rt.pointee = SlotRT(bypassRamp: controls.pointee.bypass ? 1 : 0, lastMix: controls.pointee.mix,
                            ringLength: len, ringPos: 0, delay: lat, renderErrors: 0, lastStatus: 0)
    }

    /// What the chain calls each cycle: a C function and its first argument. Audio Units: the raw render block and
    /// its invoke pointer. VST3: `vst3RenderInvoke` and the instance's render context (same signature, so the chain's
    /// audio path does not branch on the format).
    var renderTarget: (invoke: RenderInvoke, block: UnsafeRawPointer)? {
        if let vst3 { return preparedFormat == nil ? nil : (vst3RenderInvoke, UnsafeRawPointer(vst3.context)) }
        guard let block = renderBlock.map({ UnsafeRawPointer($0.toOpaque()) }) else { return nil }
        return (BlockABI.renderInvoke(of: block), block)
    }

    /// Reset the unit's DSP state (control thread).
    func resetUnit() {
        if let vst3 { vst3.reset() } else { audioUnit?.reset() }
    }
}

/// Token returned by ``PluginSlot/observeParameters(_:)``.
public final class ParameterObservation: @unchecked Sendable {
    private weak var tree: AUParameterTree?
    private var token: AUParameterObserverToken?
    private var cancelHandler: (() -> Void)?
    private let lock = NSLock()

    init(tree: AUParameterTree, token: AUParameterObserverToken) { self.tree = tree; self.token = token }

    /// An observation that is not backed by an AU parameter tree (VST3).
    init(cancel: @escaping () -> Void) { cancelHandler = cancel }

    /// The observer token (pass as `originator` to keep your own changes from being echoed back).
    var originatorToken: AUParameterObserverToken? { lock.withLock { token } }

    /// Stop observing.
    public func cancel() {
        let t: AUParameterObserverToken? = lock.withLock { let x = token; token = nil; return x }
        if let t { tree?.removeParameterObserver(t) }
        let c: (() -> Void)? = lock.withLock { let x = cancelHandler; cancelHandler = nil; return x }
        c?()
    }

    deinit { cancel() }
}

final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
}

final class ResultBox<T>: @unchecked Sendable {
    var result: Result<T, Error>?
}

import CoreAudio
import Foundation
import MPAudio
import MPEngine
import MPHost
import MPProfile

// Seams for the MPHost / metering features (T22): output effects, sidetone, processed microphone, the default-input
// switch and the wizard's live input meter; per-input effects (T27) are in InputFXServices.swift. Live implementations talk to MPHost/MPAudio; safe mode and tests get
// inert or fake ones, so no code path in safe mode can open audio I/O, instantiate plug-ins automatically or
// change a system default.

// MARK: - Effects (Audio Unit chains on the correction engine's output path)

/// Where the app's output effects live and how they reach the engine.
public protocol EffectsHosting: AnyObject, Sendable {
    /// Installed effect plug-ins (component metadata only; nothing is instantiated).
    func catalogue() -> [PluginDescriptor]
    /// Makes the engine run `profile`'s pre-/post-EQ chains (nil or no chains = none). Bypass/mix-only edits of the
    /// running profile are applied to the live units; anything else re-loads the chains off the main thread.
    /// Returns user-facing problems (missing plug-ins, rejected settings).
    func applyLive(profile: Profile?, engine: EngineControlling) async -> [String]
    /// The running unit for a saved slot (nil when that slot is not live in the engine).
    func liveSlot(id: UUID) -> PluginSlot?
    /// Loads a unit for a saved slot (with its saved settings) so the user can edit it. Explicit user action only.
    func loadForEditing(_ slot: PluginChainState.Slot) async throws -> PluginSlot
}

/// MPHost-backed effects: `PluginCatalogue` + `OutputEffects` installed through `EngineControlling.installEffects`.
public final class LiveEffectsHost: EffectsHosting, @unchecked Sendable {
    private let lock = NSLock()
    private var live: OutputEffects?
    private var liveProfileID: UUID?
    private var liveLayout: [Layout] = []
    private let policy: PluginLoadingPolicy
    private let catalogueProvider: () -> [PluginDescriptor]

    struct Layout: Equatable {
        var id: UUID
        var position: InsertPosition
        var plugin: String
        var state: String?
    }

    public init(policy: PluginLoadingPolicy = .default,
                catalogue: @escaping () -> [PluginDescriptor] = { PluginCatalogue.shared.loadCachedOrScan() }) {
        self.policy = policy
        catalogueProvider = catalogue
    }

    public func catalogue() -> [PluginDescriptor] { catalogueProvider() }

    static func layout(of profile: Profile?) -> [Layout] {
        guard let profile else { return [] }
        return InsertPosition.allCases.flatMap { pos -> [Layout] in
            let st = try? profile.pluginChainState(role: PluginChainState.Role.output(pos))
            return (st?.slots ?? []).map { Layout(id: $0.id, position: pos, plugin: $0.plugin, state: $0.state) }
        }
    }

    static func slots(of profile: Profile?) -> [UUID: PluginChainState.Slot] {
        guard let profile else { return [:] }
        var out: [UUID: PluginChainState.Slot] = [:]
        for pos in InsertPosition.allCases {
            for s in (try? profile.pluginChainState(role: PluginChainState.Role.output(pos)))?.slots ?? [] { out[s.id] = s }
        }
        return out
    }

    public func applyLive(profile: Profile?, engine: EngineControlling) async -> [String] {
        let layout = Self.layout(of: profile)
        let (current, currentID, currentLayout) = lock.withLock { (live, liveProfileID, liveLayout) }
        // Same profile, same slots in the same places with the same saved units: only bypass/mix may differ.
        if let current, currentID == profile?.id, currentLayout.map({ [$0.id, $0.position.rawValue, $0.plugin] as [AnyHashable] })
            == layout.map({ [$0.id, $0.position.rawValue, $0.plugin] as [AnyHashable] }),
           currentLayout.map(\.state) == layout.map(\.state) {
            let saved = Self.slots(of: profile)
            for (_, slot) in current.allSlots {
                guard let s = saved[slot.id] else { continue }
                if slot.isBypassed != s.bypassed { slot.isBypassed = s.bypassed }
                if slot.mix != s.mix { slot.mix = s.mix }
            }
            if current.needsReinstall { engine.installEffects(current) }
            return []
        }
        guard let profile, !layout.isEmpty else {
            engine.installEffects(nil)
            lock.withLock { live = nil; liveProfileID = profile?.id; liveLayout = [] }
            return []
        }
        let (fx, report) = await OutputEffects.restore(from: profile, policy: policy)
        engine.installEffects(fx)
        lock.withLock { live = fx; liveProfileID = profile.id; liveLayout = layout }
        return report.unavailable.map { "Missing plug-in \($0.plugin): settings kept (\($0.reason))" }
            + report.stateErrors.map { "\($0.plugin) rejected its saved settings (\($0.reason)); using defaults" }
    }

    public func liveSlot(id: UUID) -> PluginSlot? {
        lock.withLock { live?.allSlots.first { $0.slot.id == id }?.slot }
    }

    public func loadForEditing(_ s: PluginChainState.Slot) async throws -> PluginSlot {
        guard let id = PluginIdentifier(string: s.plugin) else { throw PluginHostError.invalidFormat("unparseable plug-in id \(s.plugin)") }
        let slot = try await PluginSlot.load(id, policy: policy, slotID: s.id)
        if let blob = s.stateData { try? slot.restore(stateData: blob) }
        return slot
    }
}

/// Safe mode / tests without plug-ins: an empty catalogue unless given one; never instantiates anything.
public final class InertEffectsHost: EffectsHosting, @unchecked Sendable {
    private let descriptors: [PluginDescriptor]
    private let lock = NSLock()
    private var _applied: [Profile?] = []
    /// Profiles handed to ``applyLive(profile:engine:)`` (ids), in order.
    public var appliedProfiles: [UUID?] { lock.withLock { _applied.map { $0?.id } } }
    /// The last profile handed over (with its chains).
    public var lastAppliedProfile: Profile? { lock.withLock { _applied.last ?? nil } }
    public init(catalogue: [PluginDescriptor] = []) { descriptors = catalogue }
    public func catalogue() -> [PluginDescriptor] { descriptors }
    public func applyLive(profile: Profile?, engine: EngineControlling) async -> [String] {
        lock.withLock { _applied.append(profile) }
        return []
    }
    public func liveSlot(id: UUID) -> PluginSlot? { nil }
    public func loadForEditing(_ slot: PluginChainState.Slot) async throws -> PluginSlot {
        throw WizardRefusal.safeMode
    }
}

// MARK: - Sidetone

/// The app's view of MPHost's `Sidetone` (one per configuration; the model re-creates it on settings changes that
/// need a restart).
public protocol SidetoneControlling: AnyObject {
    var state: Sidetone.State { get }
    var isRunning: Bool { get }
    var isMuted: Bool { get set }
    var gainDB: Double { get set }
    var highPassHz: Double? { get set }
    var latencyReadout: Sidetone.LatencyReadout? { get }
    var policy: LoudspeakerPolicy { get }
    func setPolicy(_ p: LoudspeakerPolicy)
    /// The output it would use now and its traits (nil = no output).
    func currentOutputTraits() -> OutputDeviceTraits?
    func evaluateCurrentOutput() -> LoudspeakerPolicy.Verdict?
    func start() throws
    func stop()
    @discardableResult
    func addStateHandler(_ h: @escaping @Sendable (Sidetone.State) -> Void) -> UUID
}

/// Builds sidetones for the given settings and policy.
public protocol SidetoneProviding: Sendable {
    func makeSidetone(settings: Sidetone.Settings, policy: LoudspeakerPolicy) -> SidetoneControlling
}

/// `MPHost.Sidetone` on real devices.
public struct LiveSidetoneProvider: SidetoneProviding {
    public init() {}
    public func makeSidetone(settings: Sidetone.Settings, policy: LoudspeakerPolicy) -> SidetoneControlling {
        LiveSidetone(Sidetone(settings: settings, policy: policy))
    }
}

final class LiveSidetone: SidetoneControlling {
    let st: Sidetone
    init(_ st: Sidetone) { self.st = st }
    var state: Sidetone.State { st.state }
    var isRunning: Bool { st.isRunning }
    var isMuted: Bool { get { st.isMuted } set { st.isMuted = newValue } }
    var gainDB: Double { get { st.gainDB } set { st.gainDB = newValue } }
    var highPassHz: Double? { get { st.highPassHz } set { st.highPassHz = newValue } }
    var latencyReadout: Sidetone.LatencyReadout? { st.latencyReadout }
    var policy: LoudspeakerPolicy { st.policy }
    func setPolicy(_ p: LoudspeakerPolicy) { st.setPolicy(p) }
    func currentOutputTraits() -> OutputDeviceTraits? {
        st.resolveOutputUID().flatMap { AudioDevice.lookup(uid: $0) }.map(OutputDeviceTraits.init)
    }
    func evaluateCurrentOutput() -> LoudspeakerPolicy.Verdict? { st.evaluateCurrentOutput() }
    func start() throws { try st.start() }
    func stop() { st.stop() }
    func addStateHandler(_ h: @escaping @Sendable (Sidetone.State) -> Void) -> UUID { st.addStateHandler(h) }
}

/// Safe mode: reports the policy verdict for nothing and refuses to start.
public struct RefusingSidetoneProvider: SidetoneProviding {
    public init() {}
    public func makeSidetone(settings: Sidetone.Settings, policy: LoudspeakerPolicy) -> SidetoneControlling {
        RefusingSidetone(policy: policy)
    }
}

final class RefusingSidetone: SidetoneControlling {
    private(set) var policy: LoudspeakerPolicy
    init(policy: LoudspeakerPolicy) { self.policy = policy }
    var state: Sidetone.State { .off }
    var isRunning: Bool { false }
    var isMuted = false
    var gainDB: Double = 0
    var highPassHz: Double? = 100
    var latencyReadout: Sidetone.LatencyReadout? { nil }
    func setPolicy(_ p: LoudspeakerPolicy) { policy = p }
    func currentOutputTraits() -> OutputDeviceTraits? { nil }
    func evaluateCurrentOutput() -> LoudspeakerPolicy.Verdict? { nil }
    func start() throws { throw WizardRefusal.safeMode }
    func stop() {}
    func addStateHandler(_ h: @escaping @Sendable (Sidetone.State) -> Void) -> UUID { UUID() }
}

// MARK: - Processed microphone (T18 driver) and the default input

/// The physical mic → input chain → hidden "MonitorPower Mic Feed" route.
public protocol ProcessedMicHosting: AnyObject, Sendable {
    /// Driver installed (`MonitorPowerVirtualDevice.isInstalled`).
    var isDriverInstalled: Bool { get }
    var isRunning: Bool { get }
    /// Starts the route from `inputUID` channel(s) through `chain` (nil = no plug-ins) into Mic Feed.
    func start(inputUID: String, channels: [Int], chain: PluginChainState?) throws
    func stop()
    /// Mic-to-feed latency, ms (nil when stopped).
    var latencyMilliseconds: Double? { get }
}

/// Reads and (only on explicit user action) changes the system default input. Never used in tests or safe mode
/// (they get `RefusingDefaultInputSwitcher` / a fake).
public protocol DefaultInputSwitching: Sendable {
    func defaultInputUID() -> String?
    func setDefaultInput(uid: String) throws
}

/// `PassthroughEngine` into Mic Feed (virtual output: no `allowPhysicalOutput`).
public final class LiveProcessedMicHost: ProcessedMicHosting, @unchecked Sendable {
    private let lock = NSLock()
    private var engine: PassthroughEngine?
    private var chain: PluginChain?
    public init() {}
    public var isDriverInstalled: Bool { MonitorPowerVirtualDevice.isInstalled }
    public var isRunning: Bool { lock.withLock { engine != nil } }

    public func start(inputUID: String, channels: [Int], chain state: PluginChainState?) throws {
        stop()
        let width = max(1, min(2, channels.count))
        var inserts: [AudioInsert] = []
        var c: PluginChain?
        if let state, !state.slots.isEmpty {
            c = PluginChain.restoreSync(state, format: InsertFormat(sampleRate: 48_000, channelCount: width)).0
            inserts.append(c!)
        }
        let cfg = PassthroughEngine.Configuration(
            inputDeviceUID: inputUID, inputChannels: Array(channels.prefix(2)),
            outputDeviceUID: MonitorPowerVirtualDevice.micFeedUID, outputChannels: [0, 1],
            ioBufferFrames: 128, allowPhysicalOutput: false)
        let e = PassthroughEngine(configuration: cfg, inserts: inserts)
        try e.start()
        lock.withLock { engine = e; chain = c }
    }

    public func stop() {
        let e = lock.withLock { () -> PassthroughEngine? in let e = engine; engine = nil; chain = nil; return e }
        e?.stop()
    }

    public var latencyMilliseconds: Double? { lock.withLock { engine }?.status.latency?.totalMilliseconds }
}

/// Safe mode / no driver: never installed, refuses to start.
public final class InertProcessedMicHost: ProcessedMicHosting, @unchecked Sendable {
    public let isDriverInstalled: Bool
    public init(driverInstalled: Bool = false) { isDriverInstalled = driverInstalled }
    public var isRunning: Bool { false }
    public func start(inputUID: String, channels: [Int], chain: PluginChainState?) throws { throw WizardRefusal.safeMode }
    public func stop() {}
    public var latencyMilliseconds: Double? { nil }
}

/// `kAudioHardwarePropertyDefaultInputDevice` — the one place the app may change a system default, and only for
/// "Use MonitorPower Mic for all apps" after an explicit click (restored on disable/quit, docs/driver.md).
public struct LiveDefaultInputSwitcher: DefaultInputSwitching {
    public init() {}
    public func defaultInputUID() -> String? { AudioDevice.defaultInput()?.uid }
    public func setDefaultInput(uid: String) throws {
        guard let dev = AudioDevice.lookup(uid: uid) else { throw MPAudioError.deviceNotFound(uid: uid) }
        var id = dev.id
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let st = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
                                            UInt32(MemoryLayout<AudioObjectID>.size), &id)
        if st != noErr { throw MPAudioError.coreAudio(status: st, operation: "set default input") }
    }
}

/// Safe mode: reads, never writes.
public struct RefusingDefaultInputSwitcher: DefaultInputSwitching {
    public init() {}
    public func defaultInputUID() -> String? { AudioDevice.defaultInput()?.uid }
    public func setDefaultInput(uid: String) throws { throw WizardRefusal.safeMode }
}

// MARK: - Live input meter (wizard level step)

/// A running input meter.
public protocol InputMeterControlling: AnyObject {
    func start() throws
    func stop()
    /// Per-channel reading since the previous call.
    func read() -> [InputLevelMeter.Level]
}

public protocol InputMetering: Sendable {
    func makeMeter(deviceUID: String, channels: [Int]) -> InputMeterControlling
}

/// MPAudio `InputLevelMeter` (input-only IOProc; no output is opened).
public struct LiveInputMetering: InputMetering {
    public init() {}
    public func makeMeter(deviceUID: String, channels: [Int]) -> InputMeterControlling {
        LiveInputMeter(InputLevelMeter(deviceUID: deviceUID, channels: channels))
    }
}

final class LiveInputMeter: InputMeterControlling {
    let m: InputLevelMeter
    init(_ m: InputLevelMeter) { self.m = m }
    func start() throws { try m.start() }
    func stop() { m.stop() }
    func read() -> [InputLevelMeter.Level] { m.read() }
}

/// Safe mode: refuses.
public struct RefusingInputMetering: InputMetering {
    public init() {}
    public func makeMeter(deviceUID: String, channels: [Int]) -> InputMeterControlling { RefusingMeter() }
}

final class RefusingMeter: InputMeterControlling {
    func start() throws { throw WizardRefusal.safeMode }
    func stop() {}
    func read() -> [InputLevelMeter.Level] { [] }
}

// MARK: - Bundle

/// The host-feature seams in one value (part of `AppEnvironment`).
public struct HostServices: @unchecked Sendable {
    public var effects: EffectsHosting
    public var sidetone: SidetoneProviding
    public var processedMic: ProcessedMicHosting
    public var defaultInput: DefaultInputSwitching
    public var inputMetering: InputMetering
    /// Per-input realtime effects (T27).
    public var inputFX: InputFXHosting

    public init(effects: EffectsHosting, sidetone: SidetoneProviding, processedMic: ProcessedMicHosting,
                defaultInput: DefaultInputSwitching, inputMetering: InputMetering,
                inputFX: InputFXHosting = InertInputFXHost()) {
        self.effects = effects; self.sidetone = sidetone; self.processedMic = processedMic
        self.defaultInput = defaultInput; self.inputMetering = inputMetering; self.inputFX = inputFX
    }

    /// Production services.
    public static func live() -> HostServices {
        HostServices(effects: LiveEffectsHost(), sidetone: LiveSidetoneProvider(), processedMic: LiveProcessedMicHost(),
                     defaultInput: LiveDefaultInputSwitcher(), inputMetering: LiveInputMetering(), inputFX: LiveInputFXHost())
    }

    /// Safe mode (and the default for test environments): the plug-in catalogue is still listed (metadata only) but
    /// nothing is instantiated automatically, no audio I/O starts and no default changes.
    public static func inert(catalogue: [PluginDescriptor] = []) -> HostServices {
        HostServices(effects: InertEffectsHost(catalogue: catalogue), sidetone: RefusingSidetoneProvider(),
                     processedMic: InertProcessedMicHost(), defaultInput: RefusingDefaultInputSwitcher(),
                     inputMetering: RefusingInputMetering())
    }
}

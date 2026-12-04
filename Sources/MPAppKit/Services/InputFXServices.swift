import Foundation
import MPAudio
import MPHost
import MPProfile

// Seam for the per-input realtime effects (T27). Live: one MPHost `InputFXSession` per input device. Safe mode and
// tests get an inert host (never opens audio I/O); previews get an in-memory fake with plausible meters.

/// One channel of a strip meter, dBFS.
public struct StripMeterReading: Equatable, Sendable {
    public var peakDB: Double
    public var rmsDB: Double
    public init(peakDB: Double, rmsDB: Double) { self.peakDB = peakDB; self.rmsDB = rmsDB }
}

/// Runs the input strips of input devices.
public protocol InputFXHosting: AnyObject, Sendable {
    /// Starts or updates the strips of `cfg.deviceUID` (blocking work happens off the caller's thread). Returns the
    /// destinations that could not run.
    func apply(_ cfg: InputDeviceStrips, options: InputFXSession.Options) async -> [InputFXSession.Issue]
    func stop(deviceUID: String)
    func stopAll()
    func isRunning(deviceUID: String) -> Bool
    /// Output traits for the safety check before anything is opened (nil = not present).
    func traits(outputUID: String) -> OutputDeviceTraits?
    /// Strip meter (after the plug-ins, before mute) since the previous read (nil = not running).
    func meters(deviceUID: String, stripID: UUID) -> [StripMeterReading]?
    /// Raw input level of a strip (before trim and plug-ins) since the previous read (nil = not running).
    func inputMeters(deviceUID: String, stripID: UUID) -> [StripMeterReading]?
    /// State of each destination engine of an input device (empty = nothing running).
    func destinationStates(deviceUID: String) -> [String: InputFXEngine.State]
    func latency(deviceUID: String, stripID: UUID) -> [InputFXSession.StripLatency]
    /// The running unit of a strip's slot (plug-in editor).
    func liveSlot(deviceUID: String, stripID: UUID, slotID: UUID) -> PluginSlot?
    /// Loads a unit for a saved slot so the user can edit it. Explicit user action only.
    func loadForEditing(_ slot: PluginChainState.Slot) async throws -> PluginSlot
}

/// MPHost-backed: one `InputFXSession` per input device, driven from a private serial queue.
public final class LiveInputFXHost: InputFXHosting, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [String: InputFXSession] = [:]
    private var epochs: [String: Int] = [:]
    private var globalEpoch = 0
    private let queue = DispatchQueue(label: "MPAppKit.InputFX")
    private let policy: PluginLoadingPolicy

    public init(policy: PluginLoadingPolicy = .default) { self.policy = policy }

    public func apply(_ cfg: InputDeviceStrips, options: InputFXSession.Options) async -> [InputFXSession.Issue] {
        var o = options
        o.loadingPolicy = policy
        let opts = o
        let epoch = lock.withLock { (epochs[cfg.deviceUID, default: 0], globalEpoch) }
        return await withCheckedContinuation { cont in
            queue.async {
                // A stop() issued after this apply was requested wins: never reopen a device the user just stopped.
                guard self.lock.withLock({ (self.epochs[cfg.deviceUID, default: 0], self.globalEpoch) }) == epoch else { return cont.resume(returning: []) }
                let s: InputFXSession = self.lock.withLock {
                    if let s = self.sessions[cfg.deviceUID] { return s }
                    let s = InputFXSession(inputDeviceUID: cfg.deviceUID, options: opts)
                    self.sessions[cfg.deviceUID] = s
                    return s
                }
                s.setOptions(opts)
                cont.resume(returning: s.apply(cfg))
            }
        }
    }

    public func stop(deviceUID: String) {
        let s = lock.withLock { () -> InputFXSession? in
            epochs[deviceUID, default: 0] += 1
            return sessions.removeValue(forKey: deviceUID)
        }
        queue.sync { s?.stop() }
    }

    public func stopAll() {
        let all = lock.withLock { () -> [InputFXSession] in
            globalEpoch += 1
            let a = Array(sessions.values); sessions = [:]; return a
        }
        queue.sync { all.forEach { $0.stop() } }
    }

    private func session(_ uid: String) -> InputFXSession? { lock.withLock { sessions[uid] } }

    public func isRunning(deviceUID: String) -> Bool { session(deviceUID)?.isRunning ?? false }
    public func traits(outputUID: String) -> OutputDeviceTraits? { AudioDevice.lookup(uid: outputUID).map(OutputDeviceTraits.init) }
    public func meters(deviceUID: String, stripID: UUID) -> [StripMeterReading]? {
        session(deviceUID)?.meters(stripID: stripID)?.map { StripMeterReading(peakDB: $0.peakDB, rmsDB: $0.rmsDB) }
    }
    public func inputMeters(deviceUID: String, stripID: UUID) -> [StripMeterReading]? {
        session(deviceUID)?.inputMeters(stripID: stripID)?.map { StripMeterReading(peakDB: $0.peakDB, rmsDB: $0.rmsDB) }
    }
    public func destinationStates(deviceUID: String) -> [String: InputFXEngine.State] { session(deviceUID)?.engineStates ?? [:] }
    public func latency(deviceUID: String, stripID: UUID) -> [InputFXSession.StripLatency] {
        session(deviceUID)?.latency(stripID: stripID) ?? []
    }
    public func liveSlot(deviceUID: String, stripID: UUID, slotID: UUID) -> PluginSlot? {
        session(deviceUID)?.liveSlot(stripID: stripID, slotID: slotID)
    }
    public func loadForEditing(_ s: PluginChainState.Slot) async throws -> PluginSlot {
        guard let id = PluginIdentifier(string: s.plugin) else { throw PluginHostError.invalidFormat("unparseable plug-in id \(s.plugin)") }
        let slot = try await PluginSlot.load(id, policy: policy, slotID: s.id)
        if let blob = s.stateData { try? slot.restore(stateData: blob) }
        return slot
    }
}

/// Safe mode / tests: records what it is given, never opens audio I/O.
public final class InertInputFXHost: InputFXHosting, @unchecked Sendable {
    private let lock = NSLock()
    private var _applied: [InputDeviceStrips] = []
    private var running: Set<String> = []
    private let outputTraits: [String: OutputDeviceTraits]
    /// When true, `apply` pretends the destinations started (view-model tests); otherwise it refuses (safe mode).
    private let simulate: Bool

    public init(outputTraits: [OutputDeviceTraits] = [], simulateRunning: Bool = false) {
        self.outputTraits = Dictionary(outputTraits.map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        simulate = simulateRunning
    }

    /// Configurations handed to ``apply(_:options:)``, in order.
    public var applied: [InputDeviceStrips] { lock.withLock { _applied } }

    public func apply(_ cfg: InputDeviceStrips, options: InputFXSession.Options) async -> [InputFXSession.Issue] {
        lock.withLock { _applied.append(cfg) }
        guard simulate else {
            return [InputFXSession.Issue(deviceUID: cfg.deviceUID, kind: .failed, message: "Safe mode: input effects never open audio devices")]
        }
        lock.withLock { _ = running.insert(cfg.deviceUID) }
        return []
    }
    public func stop(deviceUID: String) { lock.withLock { _ = running.remove(deviceUID) } }
    public func stopAll() { lock.withLock { running = [] } }
    public func isRunning(deviceUID: String) -> Bool { lock.withLock { running.contains(deviceUID) } }
    public func traits(outputUID: String) -> OutputDeviceTraits? { outputTraits[outputUID] }
    public func meters(deviceUID: String, stripID: UUID) -> [StripMeterReading]? {
        isRunning(deviceUID: deviceUID) ? [StripMeterReading(peakDB: -18, rmsDB: -26)] : nil
    }
    /// Raw input level the fake reports while running (tests set it to check the "no signal" hint).
    public var inputLevelDB: Double {
        get { lock.withLock { _inputLevelDB } }
        set { lock.withLock { _inputLevelDB = newValue } }
    }
    private var _inputLevelDB = -12.0
    public func inputMeters(deviceUID: String, stripID: UUID) -> [StripMeterReading]? {
        isRunning(deviceUID: deviceUID) ? [StripMeterReading(peakDB: inputLevelDB, rmsDB: inputLevelDB - 8)] : nil
    }
    /// Destination states the fake reports (tests); default: every destination of the last applied setup is running.
    public var stateOverrides: [String: InputFXEngine.State] {
        get { lock.withLock { _overrides } }
        set { lock.withLock { _overrides = newValue } }
    }
    private var _overrides: [String: InputFXEngine.State] = [:]
    public func destinationStates(deviceUID: String) -> [String: InputFXEngine.State] {
        guard isRunning(deviceUID: deviceUID), let cfg = lock.withLock({ _applied.last(where: { $0.deviceUID == deviceUID }) }) else { return [:] }
        let devs = Set(cfg.strips.flatMap { $0.routes.filter(\.enabled).map(\.destination.deviceUID) })
        let o = stateOverrides
        return Dictionary(uniqueKeysWithValues: devs.map { ($0, o[$0] ?? .running) })
    }
    public func latency(deviceUID: String, stripID: UUID) -> [InputFXSession.StripLatency] { [] }
    public func liveSlot(deviceUID: String, stripID: UUID, slotID: UUID) -> PluginSlot? { nil }
    public func loadForEditing(_ slot: PluginChainState.Slot) async throws -> PluginSlot { throw WizardRefusal.safeMode }
}

/// Previews: "running" strips with steady invented levels and a 5–7 ms latency.
final class PreviewInputFXHost: InputFXHosting, @unchecked Sendable {
    private let lock = NSLock()
    private var configs: [String: InputDeviceStrips] = [:]
    let outputTraits: [String: OutputDeviceTraits]

    init(outputTraits: [OutputDeviceTraits]) {
        self.outputTraits = Dictionary(outputTraits.map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
    }

    func apply(_ cfg: InputDeviceStrips, options: InputFXSession.Options) async -> [InputFXSession.Issue] {
        lock.withLock { configs[cfg.deviceUID] = cfg }
        return []
    }
    func stop(deviceUID: String) { lock.withLock { _ = configs.removeValue(forKey: deviceUID) } }
    func stopAll() { lock.withLock { configs = [:] } }
    func isRunning(deviceUID: String) -> Bool { lock.withLock { configs[deviceUID] != nil } }
    func traits(outputUID: String) -> OutputDeviceTraits? { outputTraits[outputUID] }
    func meters(deviceUID: String, stripID: UUID) -> [StripMeterReading]? {
        guard let s = lock.withLock({ configs[deviceUID]?.strip(id: stripID) }) else { return nil }
        let base = -14.0 - Double(s.layout.channels[0] * 5 % 17)
        return (0..<s.layout.width).map { StripMeterReading(peakDB: base - Double($0) * 2.5, rmsDB: base - 9 - Double($0) * 2.5) }
    }
    func inputMeters(deviceUID: String, stripID: UUID) -> [StripMeterReading]? {
        meters(deviceUID: deviceUID, stripID: stripID)?.map { StripMeterReading(peakDB: $0.peakDB - 4, rmsDB: $0.rmsDB - 4) }
    }
    func destinationStates(deviceUID: String) -> [String: InputFXEngine.State] {
        guard let cfg = lock.withLock({ configs[deviceUID] }) else { return [:] }
        return Dictionary(uniqueKeysWithValues: Set(cfg.strips.flatMap { $0.routes.filter(\.enabled).map(\.destination.deviceUID) }).map { ($0, .running) })
    }
    func latency(deviceUID: String, stripID: UUID) -> [InputFXSession.StripLatency] {
        guard let s = lock.withLock({ configs[deviceUID]?.strip(id: stripID) }) else { return [] }
        let devices = Set(s.routes.filter(\.enabled).map(\.destination.deviceUID)).sorted()
        return devices.map { InputFXSession.StripLatency(deviceUID: $0, insertFrames: (s.chain?.slots.count ?? 0) > 1 ? 96 : 0,
                                                         pathFrames: 256, bufferFrames: 128, sampleRate: 48_000) }
    }
    func liveSlot(deviceUID: String, stripID: UUID, slotID: UUID) -> PluginSlot? { nil }
    func loadForEditing(_ slot: PluginChainState.Slot) async throws -> PluginSlot { throw WizardRefusal.safeMode }
}

// MARK: - Preview scenario

extension PreviewRenderer {
    /// Waits (≤ 1 s) for the Microphones tab's level overview to start on the fake meter (T66).
    @MainActor
    static func waitForLevels(_ m: InputFXModel) async {
        for _ in 0..<100 where m.levelState != .running || m.levelMeterDevice != m.deviceUID || m.channelLevels.count != min(m.channelCount, InputFXModel.maxMeteredChannels) {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

/// Sample input-effects setup for `--render-previews`: the 8-input "Virtual Loop" as one stereo strip (keys), two mono
/// strips (vocal with EQ + limiter, guitar panned and muted) and four unprocessed inputs, routed to the interface's
/// headphone outputs 3–4 (confirmed); the vocal also goes to other apps (MonitorPower Mic).
@MainActor
enum InputFXPreviewScenario {
    nonisolated static let outputTraits = [
        OutputDeviceTraits(uid: PreviewDevices.interface.uid, name: PreviewDevices.interface.name, transport: .usb),
        OutputDeviceTraits(uid: PreviewDevices.laptop.uid, name: PreviewDevices.laptop.name, transport: .builtIn, dataSourceName: "Headphones"),
        OutputDeviceTraits(uid: PreviewDevices.loop.uid, name: PreviewDevices.loop.name, transport: .virtual),
    ]

    static func prepare(_ app: AppModel) async {
        let m = app.inputFX
        m.loadCatalogue()
        m.selectDevice(PreviewDevices.loop.uid)
        app.settings.update { s in
            let c = LoudspeakerPolicy.Confirmation(uid: PreviewDevices.interface.uid, dataSourceName: nil)
            if !s.sidetoneConfirmations.contains(c) { s.sidetoneConfirmations.append(c) }
        }
        m.addStrip(stereo: true)
        m.addStrip(stereo: false)
        m.addStrip(stereo: false)
        let ids = m.strips.map(\.id)
        guard ids.count == 3 else { return }
        for id in ids {
            m.addRoute(.monitor, to: id)
            if let r = m.strips.first(where: { $0.id == id })?.routes.last {
                m.setRouteDevice(r.id, in: id, PreviewDevices.interface.uid)
                m.setRouteChannels(r.id, in: id, [2, 3])
            }
        }
        m.rename(ids[0], "Keys")
        m.rename(ids[1], "Vocal")
        m.rename(ids[2], "Guitar")
        if let eq = PreviewCatalogue.all.first(where: { $0.name == "AUNBandEQ" }) { m.addEffect(eq, to: ids[1]) }
        if let lim = PreviewCatalogue.all.first(where: { $0.name == "AUPeakLimiter" }) { m.addEffect(lim, to: ids[1]) }
        if let comp = PreviewCatalogue.all.first(where: { $0.name == "Example Compressor" }) { m.addEffect(comp, to: ids[2]) }
        m.setSends(ids[0], to: .otherApps, false)
        m.setSends(ids[2], to: .otherApps, false)
        m.setSends(ids[1], to: .otherApps, true)
        m.setGain(ids[1], 6)
        m.setPan(ids[2], -0.3)
        m.setMuted(ids[2], true)
        m.setGain(ids[0], -4)
        m.start()
        await m.settled()
    }
}

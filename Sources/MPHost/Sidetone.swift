import Foundation
import MPAudio
import MPCore
import MPEngine
import MPProfile

/// What the sidetone needs from a running passthrough (``PassthroughEngine`` in production, a fake in tests).
public protocol PassthroughControlling: AnyObject {
    func start() throws
    func stop()
    var isMuted: Bool { get set }
    var gainDB: Double { get set }
    var status: PassthroughEngine.Status { get }
}

extension PassthroughEngine: PassthroughControlling {}

/// Device access the sidetone uses; injectable so the policy logic is testable with fake devices and events.
public struct SidetoneEnvironment {
    public var events: DeviceEventSource
    /// Output traits for a UID (nil = not present).
    public var traits: (String) -> OutputDeviceTraits?
    public var defaultOutputUID: () -> String?
    public var defaultInputUID: () -> String?
    /// Output channel count of a device (to pick mono vs stereo).
    public var outputChannelCount: (String) -> Int
    public var makeEngine: (PassthroughEngine.Configuration, [AudioInsert], DeviceEventSource) -> PassthroughControlling

    public init(events: DeviceEventSource, traits: @escaping (String) -> OutputDeviceTraits?,
                defaultOutputUID: @escaping () -> String?, defaultInputUID: @escaping () -> String?,
                outputChannelCount: @escaping (String) -> Int,
                makeEngine: @escaping (PassthroughEngine.Configuration, [AudioInsert], DeviceEventSource) -> PassthroughControlling) {
        self.events = events; self.traits = traits; self.defaultOutputUID = defaultOutputUID
        self.defaultInputUID = defaultInputUID; self.outputChannelCount = outputChannelCount; self.makeEngine = makeEngine
    }

    /// Real Core Audio devices.
    public static func live() -> SidetoneEnvironment {
        SidetoneEnvironment(
            events: AudioDeviceMonitor(),
            traits: { AudioDevice.lookup(uid: $0).map(OutputDeviceTraits.init) },
            defaultOutputUID: { AudioDevice.defaultOutput()?.uid },
            defaultInputUID: { AudioDevice.defaultInput()?.uid },
            outputChannelCount: { AudioDevice.lookup(uid: $0)?.outputChannels ?? 0 },
            makeEngine: { PassthroughEngine(configuration: $0, inserts: $1, events: $2) })
    }
}

/// Optional "duck the sidetone when system audio is loud" source (documented seam, not implemented: it would read
/// the correction engine's output level, e.g. a meter on `CorrectionEngine`, and return attenuation in dB).
public protocol SidetoneDuckingSource: AnyObject {
    /// Attenuation to apply now, ≤ 0 dB.
    func currentDuckingDB() -> Double
}

/// Mic → headphones monitor ("hear yourself") on top of ``PassthroughEngine``.
///
/// Signal: input channel → [optional input ``PluginChain``] → high-pass → gain → limiter (``EQRenderer``, zero
/// latency) → both ears (or left only) → output; mute and ducking are ramped gains after the limiter.
///
/// Safety, on top of ``PhysicalOutputGuard`` (physical outputs need ``Settings/allowPhysicalOutput``):
/// * ``LoudspeakerPolicy`` refuses loudspeakers and asks for confirmation on ambiguous outputs before starting;
/// * whenever the output's device or data source changes (or the default output switches, in `.systemDefault`
///   mode) the new output is re-evaluated; a refusal **auto-mutes** immediately (state ``State/autoMuted(_:)``)
///   and the user must unmute explicitly after fixing it;
/// * the limiter ceiling bounds the level in the ears whatever the gain.
///
/// One-toggle UI: `try sidetone.start()` / `sidetone.stop()`, `sidetone.isMuted.toggle()`, a gain slider on
/// ``gainDB``, a label from ``latencyReadout``. When ``start()`` throws ``SidetoneError/needsConfirmation(_:)``,
/// show the reason and offer "I'm on headphones" → ``confirmHeadphonesForCurrentOutput()`` then start again.
public final class Sidetone: @unchecked Sendable {

    public enum Output: Sendable, Equatable, Codable {
        /// Follow the system default output (re-evaluated on every switch).
        case systemDefault
        case device(uid: String)
    }

    public struct Settings: Sendable, Equatable, Codable {
        /// nil = system default input.
        public var inputDeviceUID: String?
        public var inputChannel: Int
        public var output: Output
        /// Explicit output channels; nil = [0, 1] (or [0] on a mono device; [0] only when `monoToBothEars` is false).
        public var outputChannels: [Int]?
        /// Monitor level before the limiter, dB (−60…+24).
        public var gainDB: Double
        /// High-pass corner (rumble/handling/plosives); nil = off.
        public var highPassHz: Double?
        /// Limiter ceiling, dBFS (≤ 0).
        public var limiterCeilingDB: Double
        /// Mono mic into both ears (default) or the first output channel only.
        public var monoToBothEars: Bool
        /// IO buffer request; small = low latency, more CPU.
        public var ioBufferFrames: Int
        /// Required for any physical output (headphones are physical). The app sets it; tests leave it off.
        public var allowPhysicalOutput: Bool

        public init(inputDeviceUID: String? = nil, inputChannel: Int = 0, output: Output = .systemDefault,
                    outputChannels: [Int]? = nil, gainDB: Double = 0, highPassHz: Double? = 100,
                    limiterCeilingDB: Double = -6, monoToBothEars: Bool = true, ioBufferFrames: Int = 64,
                    allowPhysicalOutput: Bool = false) {
            self.inputDeviceUID = inputDeviceUID; self.inputChannel = inputChannel; self.output = output
            self.outputChannels = outputChannels; self.gainDB = gainDB; self.highPassHz = highPassHz
            self.limiterCeilingDB = limiterCeilingDB; self.monoToBothEars = monoToBothEars
            self.ioBufferFrames = ioBufferFrames; self.allowPhysicalOutput = allowPhysicalOutput
        }
    }

    public enum State: Sendable, Equatable {
        case off
        case on
        /// Muted by the user.
        case muted
        /// Muted by the safety policy (output changed to something refused). Unmute after fixing the output.
        case autoMuted(String)
        case failed(String)
    }

    public struct LatencyReadout: Sendable, Equatable {
        public var milliseconds: Double
        public var frames: Int
        /// nil when unnoticeable, otherwise advice for the UI.
        public var guidance: String?

        public init(milliseconds: Double, frames: Int, guidance: String?) {
            self.milliseconds = milliseconds; self.frames = frames; self.guidance = guidance
        }
    }

    public private(set) var settings: Settings
    public private(set) var policy: LoudspeakerPolicy
    public let inputChain: PluginChain?
    /// The EQ stage (HPF + gain + limiter).
    public let processor: EQRenderer
    public weak var duckingSource: SidetoneDuckingSource?

    private let env: SidetoneEnvironment
    private let lock = NSRecursiveLock()
    private var engine: PassthroughControlling?
    private var _state: State = .off
    private var currentOutputUID: String?
    private var currentTraits: OutputDeviceTraits?
    private var eventToken: UUID?
    private var handlers: [UUID: @Sendable (State) -> Void] = [:]
    /// Device events are handled here (never on the event source's own queue, which `stop()` may sync on).
    private let eventQueue = DispatchQueue(label: "MPHost.Sidetone.events")

    public enum SidetoneError: Error, Equatable, CustomStringConvertible {
        case noOutput
        case noInput
        case refused(String)
        case needsConfirmation(String)
        public var description: String {
            switch self {
            case .noOutput: return "No output device"
            case .noInput: return "No input device"
            case let .refused(r): return "Refused: \(r)"
            case let .needsConfirmation(r): return "Needs confirmation: \(r)"
            }
        }
    }

    public init(settings: Settings = Settings(), policy: LoudspeakerPolicy = LoudspeakerPolicy(),
                inputChain: PluginChain? = nil, environment: SidetoneEnvironment = .live()) {
        self.settings = settings
        self.policy = policy
        self.inputChain = inputChain
        env = environment
        processor = EQRenderer(configuration: EQRenderer.Configuration(
            maxChannels: 1, maxSections: 4, maxFramesPerSlice: 1024, transitionSeconds: 0.02,
            limiter: EQRenderer.LimiterSettings(enabled: true, thresholdDB: min(0, settings.limiterCeilingDB), releaseSeconds: 0.1)))
        applyEQ()
    }

    deinit {
        if let t = eventToken { env.events.removeHandler(t) }
        engine?.stop()
    }

    // MARK: State

    public var state: State { lock.withLock { _state } }
    public var isRunning: Bool { lock.withLock { engine != nil } }

    @discardableResult
    public func addStateHandler(_ h: @escaping @Sendable (State) -> Void) -> UUID {
        let t = UUID(); lock.withLock { handlers[t] = h }; return t
    }

    private func setState(_ s: State) {
        let hs: [@Sendable (State) -> Void] = lock.withLock {
            guard _state != s else { return [] }
            _state = s
            return Array(handlers.values)
        }
        for h in hs { h(s) }
    }

    /// The output the sidetone would use now.
    public func resolveOutputUID() -> String? {
        switch settings.output {
        case .systemDefault: return env.defaultOutputUID()
        case let .device(uid): return uid
        }
    }

    /// Policy verdict for the output the sidetone would use now (for the UI before enabling).
    public func evaluateCurrentOutput() -> LoudspeakerPolicy.Verdict? {
        guard let uid = resolveOutputUID(), let t = env.traits(uid) else { return nil }
        return policy.evaluate(t)
    }

    /// Record "this output is headphones" (per device UID and data source) and return the new verdict.
    @discardableResult
    public func confirmHeadphonesForCurrentOutput() -> LoudspeakerPolicy.Verdict? {
        guard let uid = resolveOutputUID(), let t = env.traits(uid) else { return nil }
        lock.withLock { _ = policy.confirmedHeadphones.insert(.init(t)) }
        return policy.evaluate(t)
    }

    /// Replace the policy (e.g. restore persisted confirmations).
    public func setPolicy(_ p: LoudspeakerPolicy) { lock.withLock { policy = p } }

    // MARK: Start / stop

    /// Start monitoring. Throws when the output is refused or needs confirmation; nothing is opened then.
    public func start() throws {
        try lock.withLock {
            if engine != nil { return }
            guard let outUID = resolveOutputUID(), let traits = env.traits(outUID) else { throw SidetoneError.noOutput }
            switch policy.evaluate(traits) {
            case .allowed: break
            case let .needsConfirmation(r): throw SidetoneError.needsConfirmation(r)
            case let .refused(r): throw SidetoneError.refused(r)
            }
            guard let inUID = settings.inputDeviceUID ?? env.defaultInputUID() else { throw SidetoneError.noInput }
            let outChannels: [Int] = settings.outputChannels
                ?? ((settings.monoToBothEars && env.outputChannelCount(outUID) >= 2) ? [0, 1] : [0])
            let policyCopy = policy
            let cfg = PassthroughEngine.Configuration(
                inputDeviceUID: inUID, inputChannels: [settings.inputChannel], outputDeviceUID: outUID,
                outputChannels: outChannels, ioBufferFrames: settings.ioBufferFrames, gainDB: 0,
                allowPhysicalOutput: settings.allowPhysicalOutput,
                outputPolicy: { t in policyCopy.evaluate(t).isAllowed ? nil : policyCopy.evaluate(t).reason },
                refusalAction: .mute)
            var inserts: [AudioInsert] = []
            if let inputChain { inserts.append(inputChain) }
            inserts.append(EQRendererInsert(renderer: processor))
            let e = env.makeEngine(cfg, inserts, env.events)
            if case .muted = _state { e.isMuted = true }
            do { try e.start() } catch { setState(.failed("\(error)")); throw error }
            engine = e
            currentOutputUID = outUID
            currentTraits = traits
            if eventToken == nil {
                let q = eventQueue
                eventToken = env.events.addHandler { [weak self] ev in q.async { self?.handle(ev) } }
            }
            setState(e.isMuted ? .muted : .on)
        }
    }

    /// Stop monitoring and release the devices.
    public func stop() {
        lock.withLock {
            engine?.stop(); engine = nil
            if let t = eventToken { env.events.removeHandler(t); eventToken = nil }
            setState(.off)
        }
    }

    /// Quick mute. Unmuting re-checks the output policy (an auto-muted sidetone stays muted while refused).
    public var isMuted: Bool {
        get { lock.withLock { engine?.isMuted ?? (_state == .muted) } }
        set {
            lock.withLock {
                if newValue {
                    engine?.isMuted = true
                    if case .autoMuted = _state { return }
                    if engine != nil { setState(.muted) } else { _state = .muted }   // pre-mute before start()
                    return
                }
                guard let e = engine else {
                    if _state == .muted { _state = .off }
                    return
                }
                if let uid = currentOutputUID, let t = env.traits(uid) {
                    let v = policy.evaluate(t)
                    if !v.isAllowed { setState(.autoMuted(v.reason)); return }
                }
                e.isMuted = false
                setState(.on)
            }
        }
    }

    // MARK: Live settings

    /// Monitor gain (dB, −60…+24), before the limiter. Smoothly applied.
    public var gainDB: Double {
        get { lock.withLock { settings.gainDB } }
        set { lock.withLock { settings.gainDB = min(24, max(-60, newValue.isFinite ? newValue : 0)) }; applyEQ() }
    }

    /// High-pass corner (nil = off).
    public var highPassHz: Double? {
        get { lock.withLock { settings.highPassHz } }
        set { lock.withLock { settings.highPassHz = newValue }; applyEQ() }
    }

    /// Ducking seam: apply attenuation (≤ 0 dB) from a ``SidetoneDuckingSource`` poll (ramped).
    public func applyDucking(db: Double) {
        lock.withLock { engine?.gainDB = min(0, db) }
    }

    private func applyEQ() {
        let s = lock.withLock { settings }
        var filters: [PEQFilter] = []
        if let hp = s.highPassHz, hp > 0 { filters.append(PEQFilter(kind: .highPass, frequency: hp, gainDB: 0, q: 0.707)) }
        try? processor.setEQ(channels: [EQSettings(preampDB: s.gainDB, filters: filters)])
    }

    // MARK: Latency

    /// Current latency estimate with guidance (nil while off).
    public var latencyReadout: LatencyReadout? {
        guard let st = lock.withLock({ engine?.status }), let l = st.latency else { return nil }
        return Self.readout(l, transport: lock.withLock { currentTraits?.transport })
    }

    /// Guidance thresholds (speech self-monitoring): < 10 ms unnoticeable; 10–20 ms usually fine, some hear a
    /// hollow/comb tone; 20–30 ms noticeable; > 30 ms a distracting echo.
    public static func readout(_ l: PassthroughEngine.Latency, transport: AudioTransportType?) -> LatencyReadout {
        let ms = l.totalMilliseconds
        var g: String?
        if transport == .bluetooth || transport == .bluetoothLE {
            g = "Bluetooth headphones add 100–250 ms; sidetone over Bluetooth sounds like an echo. Use wired headphones."
        } else if ms > 30 {
            g = String(format: "%.0f ms is a distracting echo. Lower the IO buffer (64 frames), remove plugins with latency, or plug headphones into the same interface as the mic.", ms)
        } else if ms > 20 {
            g = String(format: "%.0f ms is noticeable. A smaller IO buffer or same-device input/output helps.", ms)
        } else if ms > 10 {
            g = String(format: "%.0f ms: fine for most people; some hear a slightly hollow tone.", ms)
        }
        return LatencyReadout(milliseconds: ms, frames: l.totalFrames, guidance: g)
    }

    // MARK: Device events

    func handle(_ e: AudioDeviceEvent) {
        lock.withLock {
            guard engine != nil else { return }
            switch e {
            case let .defaultOutputChanged(uid):
                guard settings.output == .systemDefault else { return }
                if uid != currentOutputUID { switchOutput(to: uid) }
            case let .dataSourceChanged(uid, false, _) where uid == currentOutputUID:
                reevaluate()
            case .deviceListChanged:
                if let uid = currentOutputUID, env.traits(uid) == nil { autoMute("output device disappeared") }
            default:
                break
            }
        }
    }

    private func reevaluate() {
        guard let uid = currentOutputUID, let t = env.traits(uid) else { autoMute("output device disappeared"); return }
        currentTraits = t
        let v = policy.evaluate(t)
        if !v.isAllowed { autoMute(v.reason) }
    }

    private func autoMute(_ reason: String) {
        engine?.isMuted = true
        setState(.autoMuted(reason))
    }

    /// Default output switched: refused → stop I/O on the old device and auto-mute; allowed → move, muted, and
    /// let the user unmute (a device switch is a surprise; never start sound on a new device by itself).
    private func switchOutput(to uid: String?) {
        guard let uid, let t = env.traits(uid) else { autoMute("no default output"); return }
        let v = policy.evaluate(t)
        engine?.stop(); engine = nil
        if !v.isAllowed {
            currentOutputUID = uid
            currentTraits = t
            // Keep the event subscription so the UI state stays meaningful; a later start() re-evaluates.
            setState(.autoMuted(v.reason))
            return
        }
        setState(.muted)
        do { try startLockedMuted() } catch { setState(.failed("\(error)")) }
    }

    private func startLockedMuted() throws {
        _state = .muted
        try start()
    }
}

import CoreAudio
import Foundation
import MPAudio
import MPEngine

/// What ``InputFXSession`` needs from an engine (``InputFXEngine`` in production, a fake in tests).
public protocol InputFXEngineControlling: AnyObject {
    var outputDeviceUID: String { get }
    func start() throws
    func stop()
    /// Replace the strip set (processors are prepared at the engine's rate first; lock-free while running).
    func setStrips(_ processors: [InputStripProcessor]) throws
    /// Master mute (safety auto-mute).
    var isMuted: Bool { get set }
    var state: InputFXEngine.State { get }
    var status: InputFXEngine.Status { get }
    /// Destination-bus meter for an output channel set.
    func busMeters(outputChannels: [Int]) -> LevelMeters?
}

/// Input device → every strip's own chain → output device, in one IOProc (`DuplexIOSession`: same device = one
/// IOProc, different devices = private aggregate with the output as clock main).
///
/// Safety is the same as ``PassthroughEngine``: a physical output needs ``Configuration/allowPhysicalOutput``,
/// MonitorPower Output is always refused (``PhysicalOutputGuard``) and ``Configuration/outputPolicy`` (the session
/// passes the ``LoudspeakerPolicy``) can veto; after an output data-source change the policy is re-checked and a
/// refusal **mutes** the engine (``State/autoMuted(_:)``; it never unmutes by itself).
public final class InputFXEngine: InputFXEngineControlling, @unchecked Sendable {

    public struct Configuration: Sendable {
        public var inputDeviceUID: String
        public var outputDeviceUID: String
        public var ioBufferFrames: Int?
        public var allowPhysicalOutput: Bool
        public var outputPolicy: (@Sendable (OutputDeviceTraits) -> String?)?
        public var firstCycleTimeout: TimeInterval
        public var rampSeconds: Double
        public var restartDelay: TimeInterval

        public init(inputDeviceUID: String, outputDeviceUID: String, ioBufferFrames: Int? = 128,
                    allowPhysicalOutput: Bool = false, outputPolicy: (@Sendable (OutputDeviceTraits) -> String?)? = nil,
                    firstCycleTimeout: TimeInterval = 2, rampSeconds: Double = 0.01, restartDelay: TimeInterval = 0.3) {
            self.inputDeviceUID = inputDeviceUID; self.outputDeviceUID = outputDeviceUID
            self.ioBufferFrames = ioBufferFrames; self.allowPhysicalOutput = allowPhysicalOutput
            self.outputPolicy = outputPolicy; self.firstCycleTimeout = firstCycleTimeout
            self.rampSeconds = rampSeconds; self.restartDelay = restartDelay
        }
    }

    public enum State: Sendable, Equatable {
        case idle
        case running
        /// Muted by the safety policy after an output change; unmute explicitly once the output is acceptable.
        case autoMuted(String)
        case waitingForDevice(uid: String)
        case failed(String)
    }

    public struct Status: Sendable, Equatable {
        public var state: State
        public var sampleRate: Double
        public var bufferFrames: Int
        public var usesAggregate: Bool
        public var cycles: Int
        public var callbackLoad: Double
        public var peakCallbackLoad: Double
        public var lateCycles: Int
        /// Output − input sample time of a cycle (HAL timeline; includes the IO buffer and safety offsets).
        public var ioDeltaFrames: Int
        public var inputDeviceFrames: Int
        public var outputDeviceFrames: Int

        public init(state: State, sampleRate: Double = 0, bufferFrames: Int = 0, usesAggregate: Bool = false, cycles: Int = 0,
                    callbackLoad: Double = 0, peakCallbackLoad: Double = 0, lateCycles: Int = 0, ioDeltaFrames: Int = 0,
                    inputDeviceFrames: Int = 0, outputDeviceFrames: Int = 0) {
            self.state = state; self.sampleRate = sampleRate; self.bufferFrames = bufferFrames
            self.usesAggregate = usesAggregate; self.cycles = cycles; self.callbackLoad = callbackLoad
            self.peakCallbackLoad = peakCallbackLoad; self.lateCycles = lateCycles; self.ioDeltaFrames = ioDeltaFrames
            self.inputDeviceFrames = inputDeviceFrames; self.outputDeviceFrames = outputDeviceFrames
        }

        /// Path latency without inserts: IO + both devices' reported latencies.
        public var pathFrames: Int { ioDeltaFrames + inputDeviceFrames + outputDeviceFrames }
    }

    public let configuration: Configuration
    public var outputDeviceUID: String { configuration.outputDeviceUID }

    private let queue = DispatchQueue(label: "MPHost.InputFXEngine")
    private let events: DeviceEventSource
    private var eventToken: UUID?
    private var duplex: DuplexIOSession?
    private var renderer: InputFXRenderer?
    private var processors: [InputStripProcessor]
    private var deviceLatencies = (input: 0, output: 0)
    private var wantRunning = false
    private var masterMuted = false
    private var pendingRestart: DispatchWorkItem?
    private let lock = NSLock()
    private var _state: State = .idle

    public init(configuration: Configuration, strips: [InputStripProcessor] = [], events: DeviceEventSource? = nil) {
        self.configuration = configuration
        processors = strips
        self.events = events ?? AudioDeviceMonitor()
    }

    deinit {
        if let t = eventToken { events.removeHandler(t) }
        duplex?.invalidate()
    }

    public var state: State { lock.withLock { _state } }

    private func setState(_ s: State) { lock.withLock { _state = s } }

    public var isMuted: Bool {
        get { queue.sync { masterMuted } }
        set {
            queue.sync {
                masterMuted = newValue
                renderer?.isMuted = newValue
                if !newValue, case .autoMuted = state { setState(duplex != nil ? .running : .idle) }
            }
        }
    }

    public var status: Status {
        queue.sync {
            var s = Status(state: state)
            if let duplex, let renderer {
                let st = renderer.stats.pointee
                s.sampleRate = duplex.sampleRate; s.bufferFrames = duplex.bufferFrames; s.usesAggregate = duplex.usesAggregate
                s.cycles = st.cycles; s.callbackLoad = st.loadEWMA; s.peakCallbackLoad = st.peakLoad; s.lateCycles = st.late
                s.ioDeltaFrames = Int(st.ioDelta.rounded())
                s.inputDeviceFrames = deviceLatencies.input; s.outputDeviceFrames = deviceLatencies.output
            }
            return s
        }
    }

    public func busMeters(outputChannels: [Int]) -> LevelMeters? {
        queue.sync { renderer }?.busMeters(outputChannels: outputChannels)
    }

    // MARK: Validation (no I/O)

    /// Device presence, safety and channel ranges for `strips` (shared by start and tests).
    static func validate(_ cfg: Configuration, strips: [InputStripProcessor], input: AudioDevice?,
                         output: AudioDevice?) throws -> (AudioDevice, AudioDevice) {
        guard let output else { throw PassthroughError.deviceNotFound(uid: cfg.outputDeviceUID) }
        let traits = OutputDeviceTraits(output)
        if case let .refused(r) = PhysicalOutputGuard(allowPhysicalOutput: cfg.allowPhysicalOutput).evaluate(traits) {
            throw PassthroughError.outputRefused(uid: output.uid, reason: r)
        }
        if let veto = cfg.outputPolicy?(traits) { throw PassthroughError.outputRefused(uid: output.uid, reason: veto) }
        guard let input else { throw PassthroughError.deviceNotFound(uid: cfg.inputDeviceUID) }
        for p in strips {
            for c in p.layout.channels where c < 0 || c >= input.inputChannels {
                throw PassthroughError.invalidChannel(uid: input.uid, channel: c, available: input.inputChannels)
            }
            for s in p.sends { for c in s.outputChannels where c < 0 || c >= output.outputChannels {
                throw PassthroughError.invalidChannel(uid: output.uid, channel: c, available: output.outputChannels)
            } }
        }
        if input.id != output.id, abs(input.nominalSampleRate - output.nominalSampleRate) > 0.5 {
            throw PassthroughError.sampleRateMismatch(input: input.nominalSampleRate, output: output.nominalSampleRate)
        }
        return (input, output)
    }

    // MARK: Control

    public func start() throws {
        try queue.sync {
            wantRunning = true
            if eventToken == nil {
                eventToken = events.addHandler { [weak self] e in self?.queue.async { self?.handle(e) } }
            }
            do { try buildLocked() } catch {
                wantRunning = false
                setState(.failed("\(error)"))
                throw error
            }
        }
    }

    public func stop() {
        queue.sync {
            wantRunning = false
            pendingRestart?.cancel(); pendingRestart = nil
            teardownLocked()
            if let t = eventToken { events.removeHandler(t); eventToken = nil }
            setState(.idle)
        }
    }

    public func setStrips(_ new: [InputStripProcessor]) throws {
        try queue.sync {
            if let r = renderer {
                for p in new where p.preparedSampleRate != r.sampleRate { try p.prepare(sampleRate: r.sampleRate) }
                r.setStrips(new)
            }
            processors = new
        }
    }

    private func teardownLocked() {
        duplex?.invalidate(); duplex = nil
        renderer = nil
    }

    /// The driver's hidden Mic Feed is our own virtual device: when the input device runs at another (supported) rate,
    /// the feed (and with it "MonitorPower Mic") is moved to the input's rate instead of refusing to start (T55; a
    /// Scarlett at 44.1 kHz and the Mic at 48 kHz was a hard `sampleRateMismatch`). Physical devices' rates are never
    /// changed. Returns the refreshed output device (unchanged when nothing had to move).
    static func followInputRateIfMicFeed(input: AudioDevice?, output: AudioDevice?, timeout: TimeInterval = 2) -> AudioDevice? {
        guard let input, let output, output.uid == MonitorPowerVirtualDevice.micFeedUID,
              abs(input.nominalSampleRate - output.nominalSampleRate) > 0.5,
              MonitorPowerVirtualDevice.supports(sampleRate: input.nominalSampleRate) else { return output }
        guard setNominalSampleRate(output.id, input.nominalSampleRate) == noErr else { return output }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let d = AudioDevice.lookup(uid: output.uid), abs(d.nominalSampleRate - input.nominalSampleRate) < 0.5 { return d }
            usleep(10_000)
        }
        return AudioDevice.lookup(uid: output.uid) ?? output
    }

    /// `kAudioDevicePropertyNominalSampleRate` (used only for the driver's own virtual devices).
    @discardableResult
    static func setNominalSampleRate(_ id: AudioObjectID, _ rate: Double) -> OSStatus {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var r = Float64(rate)
        return AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<Float64>.size), &r)
    }

    private func buildLocked() throws {
        teardownLocked()
        let cfg = configuration
        let input = AudioDevice.lookup(uid: cfg.inputDeviceUID)
        let output = Self.followInputRateIfMicFeed(input: input, output: AudioDevice.lookup(uid: cfg.outputDeviceUID))
        let (inDev, outDev) = try Self.validate(cfg, strips: processors, input: input, output: output)
        let d: DuplexIOSession
        do {
            d = try DuplexIOSession(input: inDev, output: outDev, ioBufferFrames: cfg.ioBufferFrames, name: "MonitorPower Input FX")
        } catch let e as DuplexIOSession.SessionError {
            switch e {
            case .notFloat32: throw PassthroughError.unsupportedFormat(e.description)
            case .aggregateTimeout: throw PassthroughError.coreAudio(e.description)
            }
        } catch { throw PassthroughError.coreAudio("\(error)") }
        let r = InputFXRenderer(sampleRate: d.sampleRate, inputChannelOffset: d.inputChannelOffset, rampSeconds: cfg.rampSeconds)
        do { for p in processors where p.preparedSampleRate != d.sampleRate { try p.prepare(sampleRate: d.sampleRate) } }
        catch { d.invalidate(); throw error }
        r.isMuted = masterMuted
        r.setStrips(processors)
        deviceLatencies = d.deviceLatencies
        let body = r.makeBlock()
        do { try d.start { i, it, o, ot in body(i, it, o, ot) } }
        catch { d.invalidate(); throw PassthroughError.coreAudio("\(error)") }
        duplex = d; renderer = r
        let deadline = Date().addingTimeInterval(cfg.firstCycleTimeout)
        while r.stats.pointee.cycles == 0 && Date() < deadline { usleep(2_000) }
        if r.stats.pointee.cycles == 0 {
            teardownLocked()
            throw PassthroughError.noAudioCycles(cfg.firstCycleTimeout)
        }
        if case .autoMuted = state, masterMuted {} else { setState(.running) }
    }

    private func handle(_ e: AudioDeviceEvent) {
        guard wantRunning else { return }
        let cfg = configuration
        switch e {
        case .deviceListChanged:
            let missing = [cfg.inputDeviceUID, cfg.outputDeviceUID].first { AudioDevice.lookup(uid: $0) == nil }
            if let missing {
                teardownLocked()
                setState(.waitingForDevice(uid: missing))
            } else if duplex == nil {
                scheduleRestart()
            }
        case let .sampleRateChanged(uid, rate) where uid == cfg.inputDeviceUID || uid == cfg.outputDeviceUID:
            // Already running at that rate (e.g. the Mic Feed moved to the input's rate just before this build).
            if let d = duplex, abs(d.sampleRate - rate) < 0.5 { return }
            teardownLocked()
            scheduleRestart()
        case let .dataSourceChanged(uid, false, _) where uid == cfg.outputDeviceUID:
            if let dev = AudioDevice.lookup(uid: uid), let veto = cfg.outputPolicy?(OutputDeviceTraits(dev)) {
                masterMuted = true
                renderer?.isMuted = true
                setState(.autoMuted(veto))
            }
        default:
            break
        }
    }

    private func scheduleRestart() {
        pendingRestart?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.wantRunning else { return }
            do { try self.buildLocked() }
            catch PassthroughError.deviceNotFound(let uid) { self.setState(.waitingForDevice(uid: uid)) }
            catch { self.wantRunning = false; self.setState(.failed("\(error)")) }
        }
        pendingRestart = item
        queue.asyncAfter(deadline: .now() + configuration.restartDelay, execute: item)
    }
}

// MARK: - Session (all strips of one input device, every destination device)

/// Runs the strips of one input device (``InputDeviceStrips``): one ``InputFXEngine`` per destination output device
/// (monitor/sidetone device, Mic Feed for the processed mic). A strip routed to two devices runs one chain instance
/// per device (each device is its own IO cycle and clock domain); both instances are restored from the same saved
/// state and receive the same live edits.
///
/// ``apply(_:)`` is the only entry point: it diffs the new configuration against what runs and
/// * applies trim/mute/pan/bypass/send levels and slot bypass/mix as lock-free words (no program change);
/// * edits a chain in place (`PluginChain.replaceAll`, lock-free) keeping unchanged units — new slots are loaded,
///   a changed state blob is restored into the live unit; a mono strip whose chain now needs dual mono gets a new
///   processor;
/// * regroups/adds/removes strips or sends by posting a new renderer program (lock-free; no restart);
/// * starts engines for new destination devices (after the safety check) and stops unused ones.
///
/// Safety: every destination output is checked with ``PhysicalOutputGuard`` (physical outputs need
/// ``Options/allowPhysicalOutput``) and the ``LoudspeakerPolicy`` (loudspeakers refused, ambiguous outputs need a
/// confirmation in ``Options/policy``) before its engine opens anything; problems come back as ``Issue``s and the
/// other devices keep running.
///
/// Threading: call from one control thread (not the main thread: loading plug-ins blocks).
public final class InputFXSession: @unchecked Sendable {
    public struct Options: Sendable {
        public var allowPhysicalOutput: Bool
        public var policy: LoudspeakerPolicy
        public var loadingPolicy: PluginLoadingPolicy

        public init(allowPhysicalOutput: Bool = false, policy: LoudspeakerPolicy = LoudspeakerPolicy(),
                    loadingPolicy: PluginLoadingPolicy = .default) {
            self.allowPhysicalOutput = allowPhysicalOutput; self.policy = policy; self.loadingPolicy = loadingPolicy
        }
    }

    /// A destination that could not run.
    public struct Issue: Sendable, Equatable {
        public enum Kind: Sendable, Equatable {
            case needsConfirmation(OutputDeviceTraits)
            case refused
            case missingDevice
            case failed
        }
        public var deviceUID: String
        public var kind: Kind
        public var message: String

        public init(deviceUID: String, kind: Kind, message: String) {
            self.deviceUID = deviceUID; self.kind = kind; self.message = message
        }
    }

    /// Per-strip latency on one destination device.
    public struct StripLatency: Sendable, Equatable {
        public var deviceUID: String
        public var insertFrames: Int
        public var pathFrames: Int
        public var bufferFrames: Int
        public var sampleRate: Double
        public var totalFrames: Int { insertFrames + pathFrames }

        public init(deviceUID: String, insertFrames: Int, pathFrames: Int, bufferFrames: Int, sampleRate: Double) {
            self.deviceUID = deviceUID; self.insertFrames = insertFrames; self.pathFrames = pathFrames
            self.bufferFrames = bufferFrames; self.sampleRate = sampleRate
        }
        public var totalMilliseconds: Double { sampleRate > 0 ? Double(totalFrames) / sampleRate * 1000 : 0 }
    }

    /// Device facts the session needs; injectable for tests.
    public struct Environment {
        public var traits: (String) -> OutputDeviceTraits?
        public var makeEngine: (InputFXEngine.Configuration, DeviceEventSource?) -> InputFXEngineControlling
        public var loadSlot: (PluginIdentifier, PluginLoadingPolicy, UUID) throws -> PluginSlot

        public init(traits: @escaping (String) -> OutputDeviceTraits?,
                    makeEngine: @escaping (InputFXEngine.Configuration, DeviceEventSource?) -> InputFXEngineControlling,
                    loadSlot: @escaping (PluginIdentifier, PluginLoadingPolicy, UUID) throws -> PluginSlot = { id, p, sid in
                        try PluginSlot.loadSync(id, policy: p, slotID: sid)
                    }) {
            self.traits = traits; self.makeEngine = makeEngine; self.loadSlot = loadSlot
        }

        public static func live(events: DeviceEventSource? = nil) -> Environment {
            Environment(traits: { AudioDevice.lookup(uid: $0).map(OutputDeviceTraits.init) },
                        makeEngine: { InputFXEngine(configuration: $0, events: $1 ?? events) })
        }
    }

    private struct Key: Hashable { var strip: UUID; var device: String }

    public let inputDeviceUID: String
    public private(set) var options: Options
    private let env: Environment
    private let lock = NSRecursiveLock()
    private var config: InputDeviceStrips?
    private var processors: [Key: InputStripProcessor] = [:]
    private var savedChains: [Key: PluginChainState] = [:]
    private var engines: [String: InputFXEngineControlling] = [:]
    /// Snapshot for readouts (meters, latency, editor), so a UI polling at 10 Hz never waits for an `apply` that is
    /// loading plug-ins or waiting for a first IO cycle.
    private let readLock = NSLock()
    private var readProcessors: [Key: InputStripProcessor] = [:]
    private var readEngines: [String: InputFXEngineControlling] = [:]

    public init(inputDeviceUID: String, options: Options = Options(), environment: Environment = .live()) {
        self.inputDeviceUID = inputDeviceUID
        self.options = options
        env = environment
    }

    deinit { stop() }

    /// Replace the options (e.g. after a headphone confirmation). Takes effect for engines started from now on.
    public func setOptions(_ o: Options) { lock.withLock { options = o } }

    /// Output devices with a running (or waiting) engine.
    public var activeDeviceUIDs: [String] { readLock.withLock { readEngines.keys.sorted() } }
    public var isRunning: Bool { readLock.withLock { !readEngines.isEmpty } }

    /// Called with `lock` held after every change.
    private func publishReadouts() { readLock.withLock { readProcessors = processors; readEngines = engines } }

    /// The strip's instances, ordered by destination device (the first is the "primary" for meters and the editor).
    private func readInstances(_ stripID: UUID) -> [(device: String, processor: InputStripProcessor)] {
        readLock.withLock {
            readProcessors.filter { $0.key.strip == stripID }.sorted { $0.key.device < $1.key.device }.map { ($0.key.device, $0.value) }
        }
    }

    /// Stop every engine and drop the chains.
    public func stop() {
        let es: [InputFXEngineControlling] = lock.withLock {
            let e = Array(engines.values); engines = [:]; processors = [:]; savedChains = [:]; config = nil
            publishReadouts()
            return e
        }
        for e in es { e.stop() }
    }

    /// Bring the running state in line with `cfg` (see the type's documentation). Returns destinations that could not run.
    @discardableResult
    public func apply(_ cfg: InputDeviceStrips) -> [Issue] {
        lock.lock(); defer { lock.unlock() }
        defer { publishReadouts() }
        precondition(cfg.deviceUID == inputDeviceUID, "session is for \(inputDeviceUID)")
        config = cfg
        // Destination devices from enabled routes.
        var wanted: [String: [(InputStrip, [InputStripRoute])]] = [:]
        for s in cfg.strips {
            let byDevice = Dictionary(grouping: s.routes.filter(\.enabled), by: { $0.destination.deviceUID })
            for (dev, routes) in byDevice { wanted[dev, default: []].append((s, routes)) }
        }
        var issues: [Issue] = []
        // Stop engines no longer wanted.
        for dev in engines.keys where wanted[dev] == nil {
            engines[dev]?.stop(); engines[dev] = nil
        }
        let wantedKeys = Set(wanted.flatMap { dev, entries in entries.map { Key(strip: $0.0.id, device: dev) } })
        processors = processors.filter { wantedKeys.contains($0.key) }
        savedChains = savedChains.filter { processors[$0.key] != nil }
        for dev in wanted.keys.sorted() {
            let entries = wanted[dev]!
            var list: [InputStripProcessor] = []
            for (strip, routes) in entries {
                let key = Key(strip: strip.id, device: dev)
                let sends = routes.map(InputStripProcessor.Send.init(route:))
                var p = processors[key]
                if let existing = p, existing.layout != strip.layout { p = nil }
                if let existing = p, !syncChain(existing, key: key, to: strip.chain) { p = nil }
                let proc = p ?? makeProcessor(strip, key: key, sends: sends)
                proc.setSends(sends)
                proc.gainDB = strip.gainDB; proc.isMuted = strip.muted; proc.pan = strip.pan; proc.isFXBypassed = strip.fxBypassed
                processors[key] = proc
                list.append(proc)
            }
            if let e = engines[dev] {
                do { try e.setStrips(list) } catch {
                    issues.append(Issue(deviceUID: dev, kind: .failed, message: plainMessage(error, outputUID: dev)))
                }
                continue
            }
            if let issue = safetyIssue(for: dev) { issues.append(issue); continue }
            let ecfg = InputFXEngine.Configuration(
                inputDeviceUID: inputDeviceUID, outputDeviceUID: dev, ioBufferFrames: cfg.ioBufferFrames,
                allowPhysicalOutput: options.allowPhysicalOutput && !(env.traits(dev)?.isVirtual ?? true),
                outputPolicy: Self.vetoClosure(options.policy))
            let e = env.makeEngine(ecfg, nil)
            do {
                try e.setStrips(list)
                try e.start()
                engines[dev] = e
            } catch PassthroughError.deviceNotFound(let uid) {
                issues.append(Issue(deviceUID: dev, kind: .missingDevice, message: plainMessage(PassthroughError.deviceNotFound(uid: uid), outputUID: dev)))
            } catch {
                issues.append(Issue(deviceUID: dev, kind: .failed, message: plainMessage(error, outputUID: dev)))
            }
        }
        return issues
    }

    private func name(_ uid: String) -> String {
        if uid == MonitorPowerVirtualDevice.micFeedUID { return "MonitorPower Mic" }
        return env.traits(uid)?.name ?? uid
    }

    /// What went wrong, in words a user can act on (T55: these used to be raw `PassthroughError` dumps).
    func plainMessage(_ error: Error, outputUID: String) -> String {
        let inName = name(inputDeviceUID), outName = name(outputUID)
        guard let e = error as? PassthroughError else { return "\(outName) could not start: \(error)" }
        func khz(_ r: Double) -> String { String(format: r.truncatingRemainder(dividingBy: 1000) == 0 ? "%.0f kHz" : "%.1f kHz", r / 1000) }
        switch e {
        case let .deviceNotFound(uid):
            if uid == MonitorPowerVirtualDevice.micFeedUID {
                return "The MonitorPower audio driver is not installed (needed to send to other apps)."
            }
            return uid == inputDeviceUID ? "\(inName) is not connected." : "\(name(uid)) is not connected."
        case let .sampleRateMismatch(i, o):
            if outputUID == MonitorPowerVirtualDevice.micFeedUID, MonitorPowerVirtualDevice.supports(sampleRate: i) {
                return "MonitorPower Mic could not switch to \(khz(i)) to match \(inName) (it stays at \(khz(o))). Another app may be holding it; close that app, or set \(inName) to \(khz(o)) in Audio MIDI Setup."
            }
            if outputUID == MonitorPowerVirtualDevice.micFeedUID {
                return "\(inName) runs at \(khz(i)); MonitorPower Mic only supports 44.1, 48, 88.2 or 96 kHz. Change \(inName)'s rate in Audio MIDI Setup."
            }
            return "\(inName) runs at \(khz(i)) and \(outName) at \(khz(o)). Set both to the same rate in Audio MIDI Setup (MonitorPower never changes your interfaces' rates)."
        case let .invalidChannel(uid, c, n):
            return "\(name(uid)) has no channel \(c + 1) (it has \(n)). Pick another channel."
        case let .outputRefused(_, r):
            return "\(outName) refused: \(r)."
        case .noAudioCycles:
            return "\(inName) started but delivered no audio. Check that MonitorPower may use the microphone (System Settings → Privacy & Security → Microphone) and that no other app has the interface exclusively."
        case let .unsupportedFormat(s):
            return "\(outName) uses an audio format MonitorPower can't process (\(s))."
        case let .coreAudio(s), let .invalidConfiguration(s):
            return "\(outName) could not start (\(s)). Try unplugging and reconnecting the interface."
        }
    }

    static func vetoClosure(_ policy: LoudspeakerPolicy) -> @Sendable (OutputDeviceTraits) -> String? {
        { t in
            let v = policy.evaluate(t)
            return v.isAllowed ? nil : v.reason
        }
    }

    /// Safety verdict for a destination device before anything is opened.
    func safetyIssue(for uid: String) -> Issue? {
        guard let t = env.traits(uid) else {
            return Issue(deviceUID: uid, kind: .missingDevice,
                         message: uid == MonitorPowerVirtualDevice.micFeedUID
                            ? "The MonitorPower audio driver is not installed (needed to send to other apps)." : "Output \(uid) is not connected.")
        }
        if case let .refused(r) = PhysicalOutputGuard(allowPhysicalOutput: options.allowPhysicalOutput).evaluate(t) {
            return Issue(deviceUID: uid, kind: .refused, message: r)
        }
        switch options.policy.evaluate(t) {
        case .allowed: return nil
        case let .needsConfirmation(r): return Issue(deviceUID: uid, kind: .needsConfirmation(t), message: r)
        case let .refused(r): return Issue(deviceUID: uid, kind: .refused, message: r)
        }
    }

    // MARK: Chains

    private func makeProcessor(_ strip: InputStrip, key: Key, sends: [InputStripProcessor.Send]) -> InputStripProcessor {
        var chain: PluginChain?
        if let st = strip.chain, !st.slots.isEmpty {
            let c = PluginChain(format: InsertFormat(sampleRate: 48_000, channelCount: strip.layout.width),
                                maxFrames: InputFXRenderer.sliceFrames, loadingPolicy: options.loadingPolicy)
            c.replaceAll(with: st.slots.map { loadSlot($0) })
            chain = c
            savedChains[key] = st
        } else {
            savedChains[key] = nil
        }
        return InputStripProcessor(stripID: strip.id, layout: strip.layout, chain: chain, sends: sends, gainDB: strip.gainDB,
                                   muted: strip.muted, pan: strip.pan, fxBypassed: strip.fxBypassed)
    }

    private func loadSlot(_ s: PluginChainState.Slot) -> PluginSlot {
        let slot: PluginSlot
        if let id = PluginIdentifier(string: s.plugin), let loaded = try? env.loadSlot(id, options.loadingPolicy, s.id) {
            if let blob = s.stateData { try? loaded.restore(stateData: blob) }
            slot = loaded
        } else {
            slot = .unavailable(PluginIdentifier(string: s.plugin) ?? PluginIdentifier(type: 0, subtype: 0, manufacturer: 0),
                                name: s.name, manufacturerName: s.manufacturer, reason: "could not load", state: s.stateData, slotID: s.id)
        }
        slot.isBypassed = s.bypassed
        slot.mix = s.mix
        return slot
    }

    /// Brings a running processor's chain to `state` in place. Returns false when a new processor is needed
    /// (chain appears/disappears, or a mono strip now needs dual mono).
    private func syncChain(_ p: InputStripProcessor, key: Key, to state: PluginChainState?) -> Bool {
        let wantSlots = state?.slots ?? []
        guard let chain = p.chain else { return wantSlots.isEmpty }
        if wantSlots.isEmpty { return false }
        let old = savedChains[key]
        let current = Dictionary(uniqueKeysWithValues: chain.slots.map { ($0.id, $0) })
        let oldByID = Dictionary((old?.slots ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        if wantSlots.map(\.id) == chain.slots.map(\.id) {
            // Same layout: bypass/mix (and state blobs edited elsewhere) only.
            for s in wantSlots {
                guard let live = current[s.id] else { continue }
                if live.isBypassed != s.bypassed { live.isBypassed = s.bypassed }
                if live.mix != s.mix { live.mix = s.mix }
                if s.state != oldByID[s.id]?.state, let blob = s.stateData { try? live.restore(stateData: blob) }
            }
            savedChains[key] = state
            return true
        }
        let slots = wantSlots.map { s -> PluginSlot in
            if let live = current[s.id], live.identifier.stringValue == s.plugin {
                if s.state != oldByID[s.id]?.state, let blob = s.stateData { try? live.restore(stateData: blob) }
                live.isBypassed = s.bypassed; live.mix = s.mix
                return live
            }
            return loadSlot(s)
        }
        chain.replaceAll(with: slots)
        savedChains[key] = state
        if p.chainMode == .mono, slots.contains(where: { $0.isAvailable && $0.lastFormatError != nil }) { return false }
        return true
    }

    // MARK: Readouts

    /// Strip meter (post-chain, pre-mute), from the strip's first instance. Resets peak-hold.
    public func meters(stripID: UUID) -> [LevelMeters.Level]? {
        readInstances(stripID).first?.processor.meters.read()
    }

    /// Raw input level of a strip (before trim and plug-ins), from its first instance. Resets peak-hold.
    public func inputMeters(stripID: UUID) -> [LevelMeters.Level]? {
        readInstances(stripID).first?.processor.inputMeters.read()
    }

    /// Latency of a strip on each destination device (chain + IO + device latencies).
    public func latency(stripID: UUID) -> [StripLatency] {
        let engs = readLock.withLock { readEngines }
        let items = readInstances(stripID).compactMap { d, p in engs[d].map { (d, p, $0) } }
        return items.map { dev, p, e in
            let st = e.status
            return StripLatency(deviceUID: dev, insertFrames: p.latencyFrames, pathFrames: st.pathFrames,
                                bufferFrames: st.bufferFrames, sampleRate: st.sampleRate)
        }.sorted { $0.deviceUID < $1.deviceUID }
    }

    /// The running unit for a saved slot of a strip (first instance), for the plug-in editor.
    public func liveSlot(stripID: UUID, slotID: UUID) -> PluginSlot? {
        readInstances(stripID).first?.processor.chain?.slot(id: slotID)
    }

    /// The processor(s) of a strip (tests, diagnostics).
    public func processors(stripID: UUID) -> [InputStripProcessor] {
        readInstances(stripID).map(\.processor)
    }

    /// Engine states by output device.
    public var engineStates: [String: InputFXEngine.State] { readLock.withLock { readEngines }.mapValues(\.state) }

    /// Bus meter of a destination.
    public func busMeters(deviceUID: String, outputChannels: [Int]) -> LevelMeters? {
        readLock.withLock { readEngines[deviceUID] }?.busMeters(outputChannels: outputChannels)
    }
}

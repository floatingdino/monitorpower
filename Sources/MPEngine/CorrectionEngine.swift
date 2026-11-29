import CoreAudio
import Foundation
import MPAudio
import MPCore
import MPProfile

/// Errors from ``CorrectionEngine``. Each case says exactly what failed and what the user/caller can do.
public enum CorrectionEngineError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The tap's IOProc never ran within the first-cycle watchdog and the System Audio Recording permission is
    /// not granted to the responsible app (`status` from the read-only TCC preflight: notDetermined/denied/unknown).
    case systemAudioPermissionMissing(status: String, waitedSeconds: Double)
    /// The IOProc never ran although the permission reads as granted (device stalled or HAL problem).
    case noAudioCycles(waitedSeconds: Double)
    /// Follow-default mode, but there is no default output device.
    case noOutputDevice
    /// The selected output device is not present.
    case outputDeviceNotFound(uid: String)
    /// Rendering to a non-virtual device (or muting system audio) needs `Configuration.allowPhysicalOutput`.
    case physicalOutputNotAllowed(uid: String, name: String)
    /// The device can't be the tap aggregate's output (nested aggregate / multi-output device, no outputs…).
    case unsupportedOutputDevice(uid: String, reason: String)
    /// Another process holds the device in hog (exclusive) mode; nothing else can play to it.
    case outputDeviceHogged(uid: String, ownerPID: Int32)
    /// A Core Audio call failed.
    case coreAudio(String)
    /// Invalid engine configuration.
    case invalidConfiguration(String)

    public var description: String {
        switch self {
        case let .systemAudioPermissionMissing(s, w):
            return "No audio from the process tap after \(w) s: System Audio Recording permission is \(s) for the "
                + "responsible app. Allow it in System Settings → Privacy & Security → Screen & System Audio Recording."
        case let .noAudioCycles(w): return "Tap aggregate started but its IOProc never ran within \(w) s (permission reads granted)"
        case .noOutputDevice: return "There is no default output device"
        case let .outputDeviceNotFound(uid): return "Output device \(uid) is not connected"
        case let .physicalOutputNotAllowed(uid, name):
            return "Refusing to render to physical device \(name) [\(uid)] (or mute system audio) without allowPhysicalOutput"
        case let .unsupportedOutputDevice(uid, r): return "Output device \(uid) is not supported: \(r)"
        case let .outputDeviceHogged(uid, pid): return "Output device \(uid) is in exclusive (hog) mode, owned by pid \(pid)"
        case let .coreAudio(s): return "Core Audio error: \(s)"
        case let .invalidConfiguration(s): return "Invalid engine configuration: \(s)"
        }
    }
}

/// The live "slot-in" correction engine.
///
/// A process tap captures what other apps play, a process-private aggregate device wraps the tap with the real
/// output device as clock main, and one IOProc runs tap → ``EQRenderer`` → output device channels. With the
/// default configuration (`.global(mute: .mutedWhenTapped)`, `.followDefault`) the user keeps using the normal
/// default output while every app's output is corrected; the dry originals are silenced only while our IOProc
/// runs, so a crash or stop falls back to uncorrected audio rather than silence.
///
/// Threading: all reconfiguration runs on a private serial queue. Public methods are thread-safe. The IOProc
/// only touches preallocated memory (see ``EQRenderer``). Status is published through ``statusUpdates()`` /
/// ``addStatusHandler(_:)`` (handlers run on a private notification queue) and readable via ``status``.
///
/// Safety: by default the engine refuses to render to non-virtual devices and refuses muting sources; set
/// ``Configuration/allowPhysicalOutput`` for the real product path.
public final class CorrectionEngine: @unchecked Sendable {

    // MARK: Configuration

    /// Where the corrected audio goes.
    public enum OutputSelection: Sendable, Equatable {
        /// Follow the system default output device (rebuild on every change).
        case followDefault
        /// A fixed device; the engine waits while it is absent and resumes when it reappears.
        case device(uid: String)
    }

    /// What gets captured.
    public enum TapSource: Sendable, Equatable {
        /// Stereo mixdown of every process except this one (MPAudio `SystemAudioTap`) — the product path.
        case global(mute: SystemAudioTap.MuteBehavior, excludedPIDs: [pid_t] = [])
        /// Experimental: stereo mixdown of every process except this one, restricted to what is sent to the
        /// output device (apps pinned to other devices are left alone). Unverified live.
        case outputDeviceOnly(mute: SystemAudioTap.MuteBehavior)
        /// Unmuted tap of the given processes' output on one device stream (or, with `deviceUID == nil`, a
        /// stereo mixdown of everything they play). For tests and diagnostics; never mutes anything.
        case processes(pids: [pid_t], deviceUID: String?, stream: Int = 0)

        var mutes: Bool {
            switch self {
            case let .global(m, _), let .outputDeviceOnly(m): return m != .unmuted
            case .processes: return false
            }
        }
    }

    /// Engine options.
    public struct Configuration: Sendable {
        public var output: OutputSelection
        public var source: TapSource
        /// 0-based output-device channels to render to; nil = the device's preferred stereo pair
        /// (`kAudioDevicePropertyPreferredChannelsForStereo`), or channel 0 on mono devices.
        public var outputChannels: [Int]?
        /// Must be true to render to anything but a `.virtual` device and to use a muting source.
        public var allowPhysicalOutput: Bool
        /// First-cycle watchdog: how long to wait for the first IOProc call before failing (permission check).
        public var firstCycleTimeout: TimeInterval
        /// How long to wait for the new aggregate to publish its streams.
        public var aggregateTimeout: TimeInterval
        /// Debounce for rebuilds triggered by device events.
        public var restartDelay: TimeInterval
        /// Stall watchdog / status refresh period while running (0 disables).
        public var watchdogInterval: TimeInterval
        /// IO buffer size requested for the engine's aggregate (`kAudioDevicePropertyBufferFrameSize`, a per-client
        /// HAL property, clamped to the allowed range). nil = HAL default (typically 512). Smaller = less added
        /// latency, more CPU wake-ups. Applied right after the aggregate starts.
        public var ioBufferFrames: Int?
        /// DSP options.
        public var renderer: EQRenderer.Configuration

        public init(output: OutputSelection = .followDefault,
                    source: TapSource = .global(mute: .mutedWhenTapped),
                    outputChannels: [Int]? = nil, allowPhysicalOutput: Bool = false,
                    firstCycleTimeout: TimeInterval = 2, aggregateTimeout: TimeInterval = 2,
                    restartDelay: TimeInterval = 0.3, watchdogInterval: TimeInterval = 1,
                    ioBufferFrames: Int? = nil,
                    renderer: EQRenderer.Configuration = EQRenderer.Configuration()) {
            self.ioBufferFrames = ioBufferFrames
            self.output = output
            self.source = source
            self.outputChannels = outputChannels
            self.allowPhysicalOutput = allowPhysicalOutput
            self.firstCycleTimeout = firstCycleTimeout
            self.aggregateTimeout = aggregateTimeout
            self.restartDelay = restartDelay
            self.watchdogInterval = watchdogInterval
            self.renderer = renderer
        }
    }

    // MARK: Status

    /// Lifecycle phase.
    public enum Phase: Sendable, Equatable {
        case stopped
        case starting
        case running
        /// Wanted running, but the output device is absent (unplugged / no default). Resumes automatically.
        case waitingForDevice
        /// Last (re)start failed; a later device event retries.
        case failed(CorrectionEngineError)
    }

    /// The output the engine renders to.
    public struct OutputInfo: Sendable, Equatable {
        public var uid: String
        public var name: String
        /// Selected output data source (e.g. "Headphones"), when the device has one.
        public var dataSource: String?
        public var transport: AudioTransportType
        public var isVirtual: Bool
        /// 0-based device channels written.
        public var channels: [Int]
    }

    /// Latency added by the engine, in frames at ``Status/sampleRate``.
    public struct LatencyEstimate: Sendable, Equatable {
        /// Measured in the IOProc: output presentation sample time − tap input sample time.
        public var ioDeltaFrames: Int
        /// The aggregate's IO buffer size.
        public var bufferFrames: Int
        /// EQ stage (0: IIR, no look-ahead).
        public var rendererFrames: Int
        /// Output device latency + safety offset + stream latency (paid by normal playback too; not added).
        public var outputDeviceFrames: Int
        /// Best estimate of what the slot-in path adds versus playing directly: io delta + renderer.
        public var addedFrames: Int { ioDeltaFrames + rendererFrames }
    }

    /// Observable engine state.
    public struct Status: Sendable, Equatable {
        public var phase: Phase
        public var output: OutputInfo?
        /// Aggregate (= output device) nominal rate the EQ runs at.
        public var sampleRate: Double
        /// Tap stream rate (follows the tapped device; drift-compensated to `sampleRate`).
        public var tapSampleRate: Double
        public var tapChannels: Int
        public var activeProfileID: UUID?
        /// Effective bypass (user bypass or assignment bypass).
        public var bypassed: Bool
        /// IOProc cycles since the last (re)start.
        public var cycles: Int
        /// Smoothed DSP time / buffer period (0…1+).
        public var callbackLoad: Double
        /// Peak DSP time / buffer period since start.
        public var peakCallbackLoad: Double
        /// HAL processor-overload notifications on the aggregate.
        public var overloads: Int
        /// Cycles whose DSP time exceeded the buffer period.
        public var lateCycles: Int
        public var latency: LatencyEstimate?
        /// Frames the safety limiter reduced (since start).
        public var limitedFrames: Int
        /// Successful (re)builds since ``CorrectionEngine/start()``.
        public var restarts: Int
        /// Why the last rebuild happened.
        public var lastRebuildReason: String?

        static let initial = Status(phase: .stopped, output: nil, sampleRate: 0, tapSampleRate: 0, tapChannels: 0,
                                    activeProfileID: nil, bypassed: false, cycles: 0, callbackLoad: 0,
                                    peakCallbackLoad: 0, overloads: 0, lateCycles: 0, latency: nil,
                                    limitedFrames: 0, restarts: 0, lastRebuildReason: nil)
    }

    /// Returns the profile (and assignment bypass) to use for an output. Called on the engine queue before
    /// I/O starts on a new output, and on ``refreshProfile()``.
    public typealias ProfileProvider = @Sendable (OutputInfo) -> (profile: Profile?, bypassed: Bool)

    // MARK: State

    public let configuration: Configuration
    /// The DSP core (exposed for inspection; prefer the engine's apply/bypass API).
    public let renderer: EQRenderer

    private let queue = DispatchQueue(label: "MPEngine.CorrectionEngine")
    private let notifyQueue = DispatchQueue(label: "MPEngine.CorrectionEngine.notify")
    private let statusLock = NSLock()
    private var base = Status.initial
    private var handlers: [UUID: @Sendable (Status) -> Void] = [:]

    // queue-confined
    private var wantRunning = false
    private var backend: TapBackend?
    private var render: RenderState?
    private var currentOutput: OutputInfo?
    private var overloadListener: (AudioObjectID, AudioObjectPropertyListenerBlock)?
    private var monitor: AudioDeviceMonitor?
    private var monitorToken: UUID?
    private var watchdog: DispatchSourceTimer?
    private var lastCycles = 0
    private var stalledTicks = 0
    private var restartGeneration = 0
    private var restarts = 0
    private var wakeObserver: NSObjectProtocol?
    private var provider: ProfileProvider?
    private var userBypass = false
    private var assignmentBypass = false
    private var profileID: UUID?

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
        renderer = EQRenderer(configuration: configuration.renderer, sampleRate: 48_000)
    }

    deinit {
        // No queue.sync: deinit may run on the queue. Tear down directly (no other references remain).
        teardownIO()
        if let t = monitorToken { monitor?.removeHandler(t) }
        watchdog?.cancel()
        if let o = wakeObserver { NSWorkspaceBridge.remove(o) }
    }

    // MARK: Public API

    /// Start (or restart) the engine. Blocks until the first IO cycle ran or the watchdog fired.
    ///
    /// Follow-default mode with no device present returns normally in `.waitingForDevice`. A missing System
    /// Audio Recording permission throws ``CorrectionEngineError/systemAudioPermissionMissing(status:waitedSeconds:)``.
    public func start() throws {
        try queue.sync {
            if configuration.source.mutes && !configuration.allowPhysicalOutput {
                throw CorrectionEngineError.invalidConfiguration("a muting tap source requires allowPhysicalOutput (product mode)")
            }
            wantRunning = true
            restarts = 0
            setBase { $0.overloads = 0 }
            installMonitoring()
            do {
                try rebuild(reason: "start")
            } catch let e as CorrectionEngineError {
                // Configuration/permission problems won't fix themselves on a device event: disarm.
                switch e {
                case .systemAudioPermissionMissing, .invalidConfiguration, .physicalOutputNotAllowed:
                    stopLocked(phase: .failed(e))
                default:
                    break   // stay armed: a device change may resolve it
                }
                throw e
            }
        }
    }

    /// Stop I/O, destroy tap + aggregate, stop listening. Idempotent.
    public func stop() {
        queue.sync { stopLocked(phase: .stopped) }
    }

    /// Apply a profile (its effective stereo EQ). `nil` = flat. Crossfades on the audio thread.
    public func apply(profile: Profile?, assignmentBypassed: Bool = false) throws {
        try renderer.setProfile(profile)
        queue.sync {
            profileID = profile?.id
            assignmentBypass = assignmentBypassed
            renderer.setBypass(userBypass || assignmentBypass)
        }
        publish()
    }

    /// Apply a raw stereo EQ (nil = flat), tagged with an optional profile id.
    public func apply(eq: StereoEQ?, profileID id: UUID? = nil) throws {
        try renderer.setEQ(eq, profileID: id)
        queue.sync { profileID = id }
        publish()
    }

    /// User bypass (ramped, bit-transparent once settled). Combined with the assignment bypass.
    public var bypass: Bool {
        get { queue.sync { userBypass } }
        set {
            queue.sync {
                userBypass = newValue
                renderer.setBypass(userBypass || assignmentBypass)
            }
            publish()
        }
    }

    /// Install the function that picks a profile for an output (see ``ProfileResolver``). It is consulted
    /// before I/O starts on every new output and by ``refreshProfile()``.
    public func setProfileProvider(_ provider: ProfileProvider?) {
        queue.sync { self.provider = provider }
        refreshProfile()
    }

    /// Re-run the profile provider for the current output (e.g. after the profile store changed).
    public func refreshProfile() {
        queue.async { [weak self] in
            guard let self, let out = self.currentOutput else { return }
            self.applyProvider(for: out)
            self.publish()
        }
    }

    /// Current status (live counters merged in).
    public var status: Status {
        var s = statusLock.withLock { base }
        if let r = statusLock.withLock({ liveRender }) { r.merge(into: &s) }
        let st = renderer.statistics()
        s.limitedFrames = st.limitedFrames
        s.bypassed = renderer.isBypassed
        s.activeProfileID = renderer.activeProfileID
        return s
    }

    /// Register a status callback (runs on a private serial queue). Returns a token for ``removeStatusHandler(_:)``.
    @discardableResult
    public func addStatusHandler(_ handler: @escaping @Sendable (Status) -> Void) -> UUID {
        let t = UUID()
        statusLock.withLock { handlers[t] = handler }
        let s = status
        notifyQueue.async { handler(s) }
        return t
    }

    public func removeStatusHandler(_ token: UUID) {
        _ = statusLock.withLock { handlers.removeValue(forKey: token) }
    }

    /// Status changes as an `AsyncStream` (phase/device/profile changes plus a refresh every watchdog tick).
    public func statusUpdates() -> AsyncStream<Status> {
        AsyncStream(bufferingPolicy: .bufferingNewest(16)) { cont in
            let t = self.addStatusHandler { cont.yield($0) }
            cont.onTermination = { [weak self] _ in self?.removeStatusHandler(t) }
        }
    }

    // MARK: Internals (queue)

    private var liveRender: RenderState?   // guarded by statusLock (read from any thread)

    private func setBase(_ body: (inout Status) -> Void) {
        statusLock.withLock { body(&base) }
    }

    private func publish() {
        let s = status
        let hs = statusLock.withLock { Array(handlers.values) }
        notifyQueue.async { for h in hs { h(s) } }
    }

    private func stopLocked(phase: Phase) {
        wantRunning = false
        restartGeneration += 1
        teardownIO()
        if let t = monitorToken { monitor?.removeHandler(t) }
        monitorToken = nil
        monitor = nil
        watchdog?.cancel()
        watchdog = nil
        if let o = wakeObserver { NSWorkspaceBridge.remove(o); wakeObserver = nil }
        currentOutput = nil
        setBase { $0.phase = phase; $0.output = nil }
        publish()
    }

    private func teardownIO() {
        if let (id, block) = overloadListener {
            var a = EHAL.addr(kAudioDeviceProcessorOverload)
            AudioObjectRemovePropertyListenerBlock(id, &a, queue, block)
            overloadListener = nil
        }
        backend?.invalidate()
        backend = nil
        statusLock.withLock { liveRender = nil }
        render = nil      // IOProc destroyed above, safe to free
    }

    private func installMonitoring() {
        if monitor == nil {
            let m = AudioDeviceMonitor()
            monitor = m
            monitorToken = m.addHandler { [weak self] e in self?.queue.async { self?.handle(e) } }
        }
        if watchdog == nil, configuration.watchdogInterval > 0 {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + configuration.watchdogInterval, repeating: configuration.watchdogInterval)
            t.setEventHandler { [weak self] in self?.watchdogTick() }
            t.resume()
            watchdog = t
        }
        if wakeObserver == nil {
            wakeObserver = NSWorkspaceBridge.observeWake { [weak self] in
                self?.queue.async { self?.scheduleRestart("system woke from sleep") }
            }
        }
    }

    private func handle(_ e: AudioDeviceEvent) {
        guard wantRunning else { return }
        switch e {
        case .defaultOutputChanged:
            if configuration.output == .followDefault { scheduleRestart("default output changed") }
        case let .sampleRateChanged(uid, rate):
            if uid == currentOutput?.uid, rate != statusLock.withLock({ base.sampleRate }) {
                scheduleRestart("output sample rate changed to \(rate)")
            }
        case let .dataSourceChanged(uid, isInput, name):
            if !isInput, uid == currentOutput?.uid { scheduleRestart("output data source changed to \(name ?? "?")") }
        case .deviceListChanged:
            let target: String? = {
                switch configuration.output {
                case .followDefault: return AudioDevice.defaultOutput()?.uid
                case let .device(uid): return uid
                }
            }()
            let present = target.map { AudioDevice.lookup(uid: $0) != nil } ?? false
            if let cur = currentOutput, AudioDevice.lookup(uid: cur.uid) == nil {
                teardownIO()
                currentOutput = nil
                setBase { $0.phase = .waitingForDevice; $0.output = nil }
                publish()
                if present { scheduleRestart("output device removed") }
            } else if present {
                switch statusLock.withLock({ base.phase }) {
                case .waitingForDevice, .failed: scheduleRestart("device list changed")
                default: break
                }
            }
        case .defaultInputChanged, .defaultSystemOutputChanged:
            break
        }
    }

    private func scheduleRestart(_ reason: String) {
        guard wantRunning else { return }
        restartGeneration += 1
        let g = restartGeneration
        queue.asyncAfter(deadline: .now() + configuration.restartDelay) { [weak self] in
            guard let self, self.wantRunning, g == self.restartGeneration else { return }
            do { try self.rebuild(reason: reason) } catch {}   // phase already reflects the failure
        }
    }

    private func watchdogTick() {
        guard wantRunning else { return }
        if case .running = statusLock.withLock({ base.phase }), let b = backend {
            let c = b.cycles
            if c == lastCycles { stalledTicks += 1 } else { stalledTicks = 0 }
            lastCycles = c
            if stalledTicks >= 2 {
                stalledTicks = 0
                scheduleRestart("IO stalled (no cycles for \(2 * configuration.watchdogInterval) s)")
            }
        }
        publish()
    }

    private func resolveOutputDevice() throws -> AudioDevice? {
        switch configuration.output {
        case .followDefault:
            return AudioDevice.defaultOutput()
        case let .device(uid):
            return AudioDevice.lookup(uid: uid)
        }
    }

    private func validate(_ dev: AudioDevice) throws {
        guard dev.outputChannels > 0 else {
            throw CorrectionEngineError.unsupportedOutputDevice(uid: dev.uid, reason: "device has no output channels")
        }
        if dev.isAggregate {
            throw CorrectionEngineError.unsupportedOutputDevice(
                uid: dev.uid, reason: "aggregate / multi-output devices can't be nested in the tap aggregate")
        }
        if !dev.isVirtual && !configuration.allowPhysicalOutput {
            throw CorrectionEngineError.physicalOutputNotAllowed(uid: dev.uid, name: dev.name)
        }
        if let pid = EHAL.hogOwner(dev.id), pid != getpid() {
            throw CorrectionEngineError.outputDeviceHogged(uid: dev.uid, ownerPID: pid)
        }
    }

    private func makeBackend(output dev: AudioDevice) throws -> TapBackend {
        do {
            switch configuration.source {
            case let .global(mute, excluded):
                return try SystemTapBackend(mute: mute, excludedPIDs: excluded)
            case let .outputDeviceOnly(mute):
                let me = SystemAudioTap.processObject(pid: getpid()).map { [$0] } ?? []
                let d = CATapDescription(stereoGlobalTapButExcludeProcesses: me)
                d.deviceUID = dev.uid
                d.muteBehavior = mute == .muted ? .muted : (mute == .mutedWhenTapped ? .mutedWhenTapped : .unmuted)
                d.name = "MonitorPower Correction Tap (device)"
                return try DescribedTapBackend(description: d)
            case let .processes(pids, deviceUID, stream):
                let objs = pids.compactMap { SystemAudioTap.processObject(pid: $0) }
                guard !objs.isEmpty else {
                    throw CorrectionEngineError.invalidConfiguration("none of pids \(pids) is a HAL audio process yet")
                }
                let d: CATapDescription
                if let deviceUID { d = CATapDescription(processes: objs, deviceUID: deviceUID, stream: UInt(max(0, stream))) }
                else { d = CATapDescription(stereoMixdownOfProcesses: objs) }
                d.muteBehavior = .unmuted
                d.name = "MonitorPower Correction Tap (processes)"
                return try DescribedTapBackend(description: d)
            }
        } catch let e as CorrectionEngineError {
            throw e
        } catch {
            throw CorrectionEngineError.coreAudio("creating process tap: \(error)")
        }
    }

    /// Tear down and build tap + aggregate + IOProc for the current target output. Throws and records failures.
    private func rebuild(reason: String) throws {
        teardownIO()
        setBase { $0.phase = .starting; $0.lastRebuildReason = reason }
        publish()
        do {
            guard let dev = try resolveOutputDevice() else {
                currentOutput = nil
                setBase { $0.phase = .waitingForDevice; $0.output = nil }
                publish()
                return
            }
            try validate(dev)
            let wanted = configuration.outputChannels
                ?? (dev.outputChannels >= 2 ? EHAL.preferredStereo(dev.id) : [0])
            let channels = Array(wanted.filter { $0 >= 0 && $0 < dev.outputChannels }.prefix(configuration.renderer.maxChannels))
            guard !channels.isEmpty else {
                throw CorrectionEngineError.invalidConfiguration("output channels \(wanted) not on \(dev.name) (\(dev.outputChannels) outputs)")
            }
            let out = OutputInfo(uid: dev.uid, name: dev.name, dataSource: dev.outputDataSourceName,
                                 transport: dev.transportType, isVirtual: dev.isVirtual, channels: channels)
            currentOutput = out
            applyProvider(for: out)

            let b = try makeBackend(output: dev)
            let rate = dev.nominalSampleRate > 0 ? dev.nominalSampleRate : b.tapSampleRate
            try? renderer.setSampleRate(rate)
            let rs = RenderState(renderer: renderer, outputChannels: channels, sampleRate: rate)
            do {
                try b.start(outputDeviceUID: dev.uid, timeout: configuration.aggregateTimeout, render: rs.makeBlock())
            } catch {
                b.invalidate()
                throw CorrectionEngineError.coreAudio("starting tap aggregate on \(dev.name): \(error)")
            }
            backend = b
            render = rs
            if let want = configuration.ioBufferFrames, let agg = b.aggregateID {
                EHAL.setBufferFrames(agg, want)
            }
            // Aggregate rate is the output's; re-check in case it differs from the snapshot.
            if let agg = b.aggregateID, let aggRate = try? EHAL.get(agg, kAudioDevicePropertyNominalSampleRate, Float64(0)),
               aggRate > 0, aggRate != rate {
                try? renderer.setSampleRate(aggRate)
                rs.setSampleRate(aggRate)
            }
            guard b.waitForFirstCycle(timeout: configuration.firstCycleTimeout) else {
                teardownIO()
                let p = AudioPermissions.systemAudioCapture()
                let err: CorrectionEngineError = p == .authorized
                    ? .noAudioCycles(waitedSeconds: configuration.firstCycleTimeout)
                    : .systemAudioPermissionMissing(status: p.rawValue, waitedSeconds: configuration.firstCycleTimeout)
                throw err
            }
            if let agg = b.aggregateID {
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.setBase { $0.overloads += 1 } }
                var a = EHAL.addr(kAudioDeviceProcessorOverload)
                if AudioObjectAddPropertyListenerBlock(agg, &a, queue, block) == noErr { overloadListener = (agg, block) }
                rs.bufferFrames = EHAL.u32(agg, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal)
            }
            let lat = dev.latency(input: false)
            rs.outputDeviceFrames = lat.total
            restarts += 1
            lastCycles = 0
            stalledTicks = 0
            statusLock.withLock { liveRender = rs }
            setBase {
                $0.phase = .running
                $0.output = out
                $0.sampleRate = rs.sampleRate
                $0.tapSampleRate = b.tapSampleRate
                $0.tapChannels = b.tapChannelCount
                $0.restarts = restarts
            }
            publish()
        } catch let e as CorrectionEngineError {
            teardownIO()
            setBase { $0.phase = .failed(e) }
            publish()
            throw e
        }
    }

    private func applyProvider(for out: OutputInfo) {
        guard let provider else { return }
        let (p, byp) = provider(out)
        do { try renderer.setProfile(p) } catch { try? renderer.setProfile(nil) }
        profileID = p?.id
        assignmentBypass = byp
        renderer.setBypass(userBypass || assignmentBypass)
    }
}

// MARK: - Realtime render state

/// Preallocated per-stream state captured by the IOProc block. Counters are plain word stores from the IO
/// thread, read racily by the status getter (values may be one cycle stale; never torn on arm64/x86_64).
final class RenderState: @unchecked Sendable {
    struct Stats {
        var cycles = 0
        var loadEWMA = 0.0
        var peakLoad = 0.0
        var late = 0
        var ioDelta = 0.0
        var lastFrames = 0
    }

    static let maxInputs = 64
    /// Strong owner; the IO path goes through `rendererRef._withUnsafeGuaranteedRef`, which costs no retain/release.
    let renderer: EQRenderer
    private let rendererRef: Unmanaged<EQRenderer>
    let outChannels: UnsafeMutablePointer<Int>
    let outCount: Int
    let inPtrs: UnsafeMutablePointer<EQChannelPointer>
    let outPtrs: UnsafeMutablePointer<EQChannelPointer>
    let stats: UnsafeMutablePointer<Stats>
    let rate: UnsafeMutablePointer<Double>
    let ticksToNanos: Double
    var bufferFrames = 0
    var outputDeviceFrames = 0
    var sampleRate: Double { rate.pointee }

    init(renderer: EQRenderer, outputChannels: [Int], sampleRate: Double) {
        self.renderer = renderer
        rendererRef = Unmanaged.passUnretained(renderer)
        outCount = outputChannels.count
        outChannels = .allocate(capacity: max(1, outCount))
        outChannels.initialize(from: outputChannels, count: outCount)
        inPtrs = .allocate(capacity: Self.maxInputs)
        outPtrs = .allocate(capacity: max(1, outCount))
        stats = .allocate(capacity: 1)
        stats.initialize(to: Stats())
        rate = .allocate(capacity: 1)
        rate.initialize(to: sampleRate)
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        ticksToNanos = Double(tb.numer) / Double(tb.denom)
    }

    deinit {
        outChannels.deallocate()
        inPtrs.deallocate()
        outPtrs.deallocate()
        stats.deallocate()
        rate.deallocate()
    }

    func setSampleRate(_ r: Double) { rate.pointee = r }

    @inline(__always)
    static func channel(_ abl: UnsafeMutableAudioBufferListPointer, _ index: Int) -> EQChannelPointer? {
        var remaining = index
        for b in abl {
            let n = Int(b.mNumberChannels)
            if remaining < n {
                guard let d = b.mData?.assumingMemoryBound(to: Float.self) else { return nil }
                return EQChannelPointer(base: d + remaining, stride: n)
            }
            remaining -= n
        }
        return nil
    }

    /// The IOProc body. Captures `self` unretained: the engine destroys the IOProc before releasing it.
    func makeBlock() -> (TapIO) -> Void {
        let u = Unmanaged.passUnretained(self)
        return { io in u._withUnsafeGuaranteedRef { $0.renderCycle(io) } }
    }

    @inline(__always)
    func renderCycle(_ io: TapIO) {
        let t0 = mach_absolute_time()
        let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: io.input))
        var nIn = 0
        for c in 0..<min(io.tapChannelCount, Self.maxInputs) {
            if let p = Self.channel(inList, io.tapFirstChannel + c) { inPtrs[nIn] = p; nIn += 1 }
        }
        let outList = UnsafeMutableAudioBufferListPointer(io.output)
        var nOut = 0
        for k in 0..<outCount {
            if let p = Self.channel(outList, outChannels[k]) { outPtrs[nOut] = p; nOut += 1 }
        }
        if nIn > 0, nOut > 0, io.frameCount > 0 {
            let (ip, op, frames) = (inPtrs, outPtrs, io.frameCount)
            rendererRef._withUnsafeGuaranteedRef {
                $0.process(inputs: ip, inputCount: nIn, outputs: op, outputCount: nOut, frameCount: frames)
            }
        }
        let elapsed = Double(mach_absolute_time() &- t0) * ticksToNanos
        let period = Double(max(1, io.frameCount)) / max(1, rate.pointee) * 1e9
        let load = elapsed / period
        let st = stats
        st.pointee.cycles &+= 1
        st.pointee.loadEWMA += (load - st.pointee.loadEWMA) * 0.05
        if load > st.pointee.peakLoad { st.pointee.peakLoad = load }
        if load > 1 { st.pointee.late &+= 1 }
        st.pointee.ioDelta = io.outputSampleTime - io.inputSampleTime
        st.pointee.lastFrames = io.frameCount
    }

    func merge(into s: inout CorrectionEngine.Status) {
        let st = stats.pointee
        s.cycles = st.cycles
        s.callbackLoad = st.loadEWMA
        s.peakCallbackLoad = st.peakLoad
        s.lateCycles = st.late
        s.latency = CorrectionEngine.LatencyEstimate(
            ioDeltaFrames: Int(st.ioDelta.rounded()), bufferFrames: bufferFrames > 0 ? bufferFrames : st.lastFrames,
            rendererFrames: renderer.latencyFrames, outputDeviceFrames: outputDeviceFrames)
    }
}

// MARK: - Test hook

extension CorrectionEngine {
    /// Runs the exact IOProc body once on caller-built buffers (no Core Audio I/O): tap channels are read from
    /// `input` starting at `tapFirstChannel`, rendered through `renderer`, and written to `outputChannels` of
    /// `output`. Lets tests verify channel mapping without the System Audio Recording permission.
    @_spi(Testing)
    public static func simulateIOCycle(renderer: EQRenderer, outputChannels: [Int], sampleRate: Double,
                                       input: UnsafePointer<AudioBufferList>, output: UnsafeMutablePointer<AudioBufferList>,
                                       frameCount: Int, tapFirstChannel: Int, tapChannelCount: Int,
                                       inputSampleTime: Double = 0, outputSampleTime: Double = 0) -> Status {
        let rs = RenderState(renderer: renderer, outputChannels: outputChannels, sampleRate: sampleRate)
        rs.renderCycle(TapIO(input: input, output: output, frameCount: frameCount, tapFirstChannel: tapFirstChannel,
                             tapChannelCount: tapChannelCount, inputSampleTime: inputSampleTime,
                             outputSampleTime: outputSampleTime, hostTime: 0))
        var s = Status.initial
        rs.merge(into: &s)
        return s
    }
}

extension CorrectionEngine {
    /// The IOProc body as a reusable closure (for realtime-safety probes in tests). The returned object keeps
    /// the render state alive.
    @_spi(Testing)
    public static func makeIOCycleBody(renderer: EQRenderer, outputChannels: [Int], sampleRate: Double,
                                       tapFirstChannel: Int, tapChannelCount: Int)
        -> (keepAlive: AnyObject, body: (UnsafePointer<AudioBufferList>, UnsafeMutablePointer<AudioBufferList>, Int) -> Void) {
        let rs = RenderState(renderer: renderer, outputChannels: outputChannels, sampleRate: sampleRate)
        let block = rs.makeBlock()
        return (rs, { input, output, frames in
            block(TapIO(input: input, output: output, frameCount: frames, tapFirstChannel: tapFirstChannel,
                        tapChannelCount: tapChannelCount, inputSampleTime: 0, outputSampleTime: 0, hostTime: 0))
        })
    }
}

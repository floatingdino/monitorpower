import CoreAudio
import Foundation
import MPAudio
import MPEngine

/// Errors from the passthrough engine.
public enum PassthroughError: Error, Equatable, Sendable, CustomStringConvertible {
    case deviceNotFound(uid: String)
    case invalidChannel(uid: String, channel: Int, available: Int)
    case outputRefused(uid: String, reason: String)
    case sampleRateMismatch(input: Double, output: Double)
    case unsupportedFormat(String)
    case invalidConfiguration(String)
    case coreAudio(String)
    case noAudioCycles(TimeInterval)

    public var description: String {
        switch self {
        case let .deviceNotFound(u): return "No audio device with UID \(u)"
        case let .invalidChannel(u, c, n): return "Channel \(c) out of range for \(u) (has \(n))"
        case let .outputRefused(u, r): return "Output \(u) refused: \(r)"
        case let .sampleRateMismatch(i, o): return "Input runs at \(i) Hz and output at \(o) Hz (rates are never changed)"
        case let .unsupportedFormat(s): return "Unsupported IO format: \(s)"
        case let .invalidConfiguration(s): return "Invalid configuration: \(s)"
        case let .coreAudio(s): return "Core Audio: \(s)"
        case let .noAudioCycles(t): return "Device started but no IO cycle within \(t) s (microphone permission?)"
        }
    }
}

/// Input device/channels → ``AudioInsert``s (e.g. a ``PluginChain``) → gain/mute → output device/channels.
///
/// * **Same device** (input and output UIDs equal): one IOProc on the device; input and output buffers arrive in
///   the same callback, so the added latency is one IO buffer plus the device's safety offsets.
/// * **Two devices**: a process-private aggregate with the *output* device as clock main and the input device
///   drift-compensated (as `PlayRecordSession` does), one IOProc on it. Both devices must already run at the same
///   nominal rate (rates are never changed).
/// * Channel mapping: processing runs on `inputChannels.count` channels; output `k` plays processed channel
///   `min(k, count − 1)` (mono → both ears). Other output channels of the device are written as silence.
/// * Safety: output to a physical device is refused unless ``Configuration/allowPhysicalOutput`` is set, MonitorPower
///   Output is always refused (``PhysicalOutputGuard``), and ``Configuration/outputPolicy`` can veto more (the
///   sidetone's loudspeaker rule).
/// * Device events: removal of either device stops I/O (``State/waitingForDevice``) and restarts when it is back;
///   a nominal-rate change on either rebuilds (inserts re-prepared at the new rate) or fails cleanly on mismatch.
///
/// Threading: control methods are thread-safe and run their work on a private serial queue; the IOProc only touches
/// preallocated memory and calls the inserts' `process`.
public final class PassthroughEngine: @unchecked Sendable {

    public struct Configuration: Sendable {
        public var inputDeviceUID: String
        /// 0-based input channels (1…8). Their count is the processing width.
        public var inputChannels: [Int]
        /// Output device UID; may be a hidden device such as ``MonitorPowerDeviceUID/micFeed`` (looked up by UID,
        /// need not be present until ``PassthroughEngine/start()``).
        public var outputDeviceUID: String
        /// 0-based output channels.
        public var outputChannels: [Int]
        /// Requested per-client IO buffer size (clamped to the device range); nil = leave the device's.
        public var ioBufferFrames: Int?
        /// Gain applied after the inserts, dB.
        public var gainDB: Double
        /// Must be true to render to a non-virtual device.
        public var allowPhysicalOutput: Bool
        /// Extra veto on the output (return a reason to refuse). Evaluated on start and on device events.
        public var outputPolicy: (@Sendable (OutputDeviceTraits) -> String?)?
        /// Fail if the IOProc has not run within this time after start.
        public var firstCycleTimeout: TimeInterval
        /// Gain/mute ramp time.
        public var rampSeconds: Double
        /// Delay before rebuilding after a device event.
        public var restartDelay: TimeInterval
        /// What to do when ``outputPolicy`` refuses the output after a data-source change while running.
        public var refusalAction: RefusalAction

        public init(inputDeviceUID: String, inputChannels: [Int], outputDeviceUID: String, outputChannels: [Int],
                    ioBufferFrames: Int? = 128, gainDB: Double = 0, allowPhysicalOutput: Bool = false,
                    outputPolicy: (@Sendable (OutputDeviceTraits) -> String?)? = nil, firstCycleTimeout: TimeInterval = 2,
                    rampSeconds: Double = 0.01, restartDelay: TimeInterval = 0.3, refusalAction: RefusalAction = .stop) {
            self.inputDeviceUID = inputDeviceUID; self.inputChannels = inputChannels
            self.outputDeviceUID = outputDeviceUID; self.outputChannels = outputChannels
            self.ioBufferFrames = ioBufferFrames; self.gainDB = gainDB; self.allowPhysicalOutput = allowPhysicalOutput
            self.outputPolicy = outputPolicy; self.firstCycleTimeout = firstCycleTimeout
            self.rampSeconds = rampSeconds; self.restartDelay = restartDelay; self.refusalAction = refusalAction
        }
    }

    /// Reaction to a policy refusal while running.
    public enum RefusalAction: Sendable, Equatable {
        /// Tear down I/O, state `.failed`.
        case stop
        /// Keep I/O running but mute immediately (ramped over ``Configuration/rampSeconds``); the owner unmutes.
        case mute
    }

    public enum State: Sendable, Equatable {
        case idle
        case running
        /// A device disappeared; I/O restarts automatically when it returns.
        case waitingForDevice(uid: String)
        /// Stopped because of an error (not retried until ``PassthroughEngine/start()``).
        case failed(String)
    }

    /// Latency figures, in frames at ``sampleRate``.
    public struct Latency: Sendable, Equatable {
        /// Output presentation time − input capture time of the same cycle (HAL timeline; includes the IO buffer and
        /// both safety offsets).
        public var ioDeltaFrames: Int
        /// Input device + stream latency (converter/driver) reported by the HAL.
        public var inputDeviceFrames: Int
        /// Output device + stream latency reported by the HAL.
        public var outputDeviceFrames: Int
        /// Sum of insert latencies.
        public var insertFrames: Int
        public var bufferFrames: Int
        public var sampleRate: Double
        /// Mic-to-ear estimate: everything above.
        public var totalFrames: Int { ioDeltaFrames + inputDeviceFrames + outputDeviceFrames + insertFrames }
        public var totalMilliseconds: Double { sampleRate > 0 ? Double(totalFrames) / sampleRate * 1000 : 0 }
    }

    public struct Status: Sendable, Equatable {
        public var state: State
        public var sampleRate: Double
        public var usesAggregate: Bool
        public var cycles: Int
        /// Callback time / buffer period (EWMA).
        public var callbackLoad: Double
        public var peakCallbackLoad: Double
        public var lateCycles: Int
        public var latency: Latency?
    }

    public let configuration: Configuration
    /// Inserts in processing order (set at init; reorder the plugins inside a ``PluginChain`` instead).
    public let inserts: [AudioInsert]
    public let inputMeters: LevelMeters
    public let outputMeters: LevelMeters

    private let queue = DispatchQueue(label: "MPHost.PassthroughEngine")
    private let events: DeviceEventSource
    private var eventToken: UUID?
    private var io: IOSession?
    private var _state: State = .idle
    private var wantRunning = false
    private var pendingRestart: DispatchWorkItem?
    private let controls: UnsafeMutablePointer<RTControls>
    private let lock = NSLock()
    private var stateHandlers: [UUID: @Sendable (State) -> Void] = [:]

    struct RTControls {
        var gain: Float = 1
        var muted: Bool = false
    }

    /// - Parameters:
    ///   - inserts: processed in order on the input channels (planar, `inputChannels.count` wide).
    ///   - events: device-change source (default: a new `AudioDeviceMonitor`).
    public init(configuration: Configuration, inserts: [AudioInsert] = [], events: DeviceEventSource? = nil) {
        self.configuration = configuration
        self.inserts = inserts
        self.events = events ?? AudioDeviceMonitor()
        inputMeters = LevelMeters(channels: configuration.inputChannels.count)
        outputMeters = LevelMeters(channels: configuration.outputChannels.count)
        controls = .allocate(capacity: 1)
        controls.initialize(to: RTControls(gain: Float(pow(10, configuration.gainDB / 20)), muted: false))
    }

    deinit {
        if let t = eventToken { events.removeHandler(t) }
        io?.teardown()
        controls.deallocate()
    }

    // MARK: Control

    /// Gain after the inserts (ramped). Thread-safe, takes effect within one cycle.
    public var gainDB: Double {
        get { 20 * log10(Double(max(controls.pointee.gain, 1e-10))) }
        set { controls.pointee.gain = Float(pow(10, min(40, max(-120, newValue)) / 20)) }
    }

    /// Mute (ramped to exact silence). Thread-safe.
    public var isMuted: Bool {
        get { controls.pointee.muted }
        set { controls.pointee.muted = newValue }
    }

    public var state: State { lock.withLock { _state } }

    /// Observe state changes (called on the engine queue).
    @discardableResult
    public func addStateHandler(_ h: @escaping @Sendable (State) -> Void) -> UUID {
        let t = UUID()
        lock.withLock { stateHandlers[t] = h }
        return t
    }

    public func removeStateHandler(_ t: UUID) { _ = lock.withLock { stateHandlers.removeValue(forKey: t) } }

    /// Snapshot of counters and latency.
    public var status: Status {
        queue.sync {
            var s = Status(state: state, sampleRate: io?.sampleRate ?? 0, usesAggregate: io?.aggregate != nil, cycles: 0,
                           callbackLoad: 0, peakCallbackLoad: 0, lateCycles: 0, latency: nil)
            if let io {
                let st = io.render.stats.pointee
                s.cycles = st.cycles; s.callbackLoad = st.loadEWMA; s.peakCallbackLoad = st.peakLoad; s.lateCycles = st.late
                s.latency = Latency(ioDeltaFrames: Int(st.ioDelta.rounded()), inputDeviceFrames: io.inputDeviceLatency,
                                    outputDeviceFrames: io.outputDeviceLatency,
                                    insertFrames: inserts.reduce(0) { $0 + $1.latencyFrames },
                                    bufferFrames: io.bufferFrames, sampleRate: io.sampleRate)
            }
            return s
        }
    }

    /// Validate, prepare the inserts and start I/O. Throws on refusal or failure (state becomes `.failed`).
    public func start() throws {
        try queue.sync {
            wantRunning = true
            if eventToken == nil {
                eventToken = events.addHandler { [weak self] e in self?.queue.async { self?.handle(e) } }
            }
            do { try buildLocked() }
            catch {
                wantRunning = false
                setState(.failed("\(error)"))
                throw error
            }
        }
    }

    /// Stop I/O and release the devices. Idempotent.
    public func stop() {
        queue.sync {
            wantRunning = false
            pendingRestart?.cancel(); pendingRestart = nil
            io?.teardown(); io = nil
            if let t = eventToken { events.removeHandler(t); eventToken = nil }
            setState(.idle)
        }
    }

    // MARK: Build (engine queue)

    private func setState(_ s: State) {
        let handlers: [@Sendable (State) -> Void] = lock.withLock {
            guard _state != s else { return [] }
            _state = s
            return Array(stateHandlers.values)
        }
        for h in handlers { h(s) }
    }

    /// Validation shared by start and tests (no I/O).
    static func validate(_ cfg: Configuration, input: AudioDevice?, output: AudioDevice?) throws -> (AudioDevice, AudioDevice) {
        guard !cfg.inputChannels.isEmpty, cfg.inputChannels.count <= 8, !cfg.outputChannels.isEmpty else {
            throw PassthroughError.invalidConfiguration("need 1…8 input channels and ≥ 1 output channel")
        }
        guard let output else { throw PassthroughError.deviceNotFound(uid: cfg.outputDeviceUID) }
        let traits = OutputDeviceTraits(output)
        if case let .refused(r) = PhysicalOutputGuard(allowPhysicalOutput: cfg.allowPhysicalOutput).evaluate(traits) {
            throw PassthroughError.outputRefused(uid: output.uid, reason: r)
        }
        if let veto = cfg.outputPolicy?(traits) { throw PassthroughError.outputRefused(uid: output.uid, reason: veto) }
        guard let input else { throw PassthroughError.deviceNotFound(uid: cfg.inputDeviceUID) }
        for c in cfg.inputChannels where c < 0 || c >= input.inputChannels {
            throw PassthroughError.invalidChannel(uid: input.uid, channel: c, available: input.inputChannels)
        }
        for c in cfg.outputChannels where c < 0 || c >= output.outputChannels {
            throw PassthroughError.invalidChannel(uid: output.uid, channel: c, available: output.outputChannels)
        }
        if input.id != output.id, abs(input.nominalSampleRate - output.nominalSampleRate) > 0.5 {
            throw PassthroughError.sampleRateMismatch(input: input.nominalSampleRate, output: output.nominalSampleRate)
        }
        return (input, output)
    }

    private func buildLocked() throws {
        io?.teardown(); io = nil
        let cfg = configuration
        let (inDev, outDev) = try Self.validate(cfg, input: AudioDevice.lookup(uid: cfg.inputDeviceUID),
                                                output: AudioDevice.lookup(uid: cfg.outputDeviceUID))
        let session = try IOSession(configuration: cfg, input: inDev, output: outDev, inserts: inserts,
                                    controls: controls, inputMeters: inputMeters, outputMeters: outputMeters)
        io = session
        try session.start(timeout: cfg.firstCycleTimeout)
        setState(.running)
    }

    private func handle(_ e: AudioDeviceEvent) {
        guard wantRunning else { return }
        let cfg = configuration
        switch e {
        case .deviceListChanged:
            let missing = [cfg.inputDeviceUID, cfg.outputDeviceUID].first { AudioDevice.lookup(uid: $0) == nil }
            if let missing {
                if io != nil { io?.teardown(); io = nil }
                setState(.waitingForDevice(uid: missing))
            } else if io == nil {
                scheduleRestart()
            }
        case let .sampleRateChanged(uid, _) where uid == cfg.inputDeviceUID || uid == cfg.outputDeviceUID:
            io?.teardown(); io = nil
            scheduleRestart()
        case let .dataSourceChanged(uid, false, _) where uid == cfg.outputDeviceUID:
            // Re-run the output policy (e.g. headphones unplugged → built-in speakers).
            if let dev = AudioDevice.lookup(uid: uid), let veto = cfg.outputPolicy?(OutputDeviceTraits(dev)) {
                if cfg.refusalAction == .mute {
                    controls.pointee.muted = true
                } else {
                    io?.teardown(); io = nil
                    wantRunning = false
                    setState(.failed("output refused after data-source change: \(veto)"))
                }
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

    // MARK: Test hooks

    /// Run the exact IOProc body on caller buffers (no Core Audio), e.g. for realtime-safety probes.
    /// `input`/`output` are interleaved device-style buffer lists.
    static func makeRenderBody(inputChannels: [Int], outputChannels: [Int], inserts: [AudioInsert], sampleRate: Double,
                               maxFrames: Int, engine: PassthroughEngine) throws -> RenderState {
        let rs = RenderState(inputChannels: inputChannels, outputChannels: outputChannels, inserts: inserts,
                             controls: engine.controls, inputMeters: engine.inputMeters, outputMeters: engine.outputMeters,
                             sampleRate: sampleRate, maxFrames: maxFrames, rampSeconds: engine.configuration.rampSeconds)
        let fmt = InsertFormat(sampleRate: sampleRate, channelCount: inputChannels.count)
        for i in inserts { try i.prepare(format: fmt, maxFrames: maxFrames) }
        return rs
    }
}

// MARK: - IO session (one device or aggregate + IOProc)

final class IOSession {
    let device: AudioObjectID
    let aggregate: HostAggregate?
    let render: RenderState
    let sampleRate: Double
    let bufferFrames: Int
    let inputDeviceLatency: Int
    let outputDeviceLatency: Int
    private var procID: AudioDeviceIOProcID?
    private var started = false

    init(configuration cfg: PassthroughEngine.Configuration, input: AudioDevice, output: AudioDevice,
         inserts: [AudioInsert], controls: UnsafeMutablePointer<PassthroughEngine.RTControls>,
         inputMeters: LevelMeters, outputMeters: LevelMeters) throws {
        let same = input.id == output.id
        var inOffset = 0
        if same {
            device = input.id
            aggregate = nil
        } else {
            let agg = try HostAggregate(name: "MonitorPower Passthrough", subDeviceUIDs: [output.uid, input.uid],
                                        mainUID: output.uid, driftCompensate: [input.uid])
            guard agg.waitForChannels(input: output.inputChannels + input.inputChannels,
                                      output: output.outputChannels + input.outputChannels) else {
                agg.destroy()
                throw PassthroughError.coreAudio("private aggregate did not publish its channels")
            }
            device = agg.id
            aggregate = agg
            inOffset = output.inputChannels   // aggregate channel order follows the sub-device list
        }
        for scope in [kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeOutput] where !HostHAL.isFloat32IO(device, scope: scope) {
            aggregate?.destroy()
            throw PassthroughError.unsupportedFormat("IO is not Float32 linear PCM")
        }
        if let want = cfg.ioBufferFrames { HostHAL.setBufferFrames(device, want) }
        bufferFrames = HostHAL.bufferFrames(device)
        sampleRate = HostHAL.nominalRate(device)
        let inLat = input.latency(input: true), outLat = output.latency(input: false)
        inputDeviceLatency = inLat.device + inLat.stream
        outputDeviceLatency = outLat.device + outLat.stream
        let maxFrames = max(4096, bufferFrames * 2)
        render = RenderState(inputChannels: cfg.inputChannels.map { $0 + inOffset }, outputChannels: cfg.outputChannels,
                             inserts: inserts, controls: controls, inputMeters: inputMeters, outputMeters: outputMeters,
                             sampleRate: sampleRate, maxFrames: maxFrames, rampSeconds: cfg.rampSeconds)
        let fmt = InsertFormat(sampleRate: sampleRate, channelCount: cfg.inputChannels.count)
        do { for i in inserts { try i.prepare(format: fmt, maxFrames: maxFrames) } }
        catch { aggregate?.destroy(); throw error }
    }

    func start(timeout: TimeInterval) throws {
        let body = render.makeBlock()
        var pid: AudioDeviceIOProcID?
        try HostHAL.check(AudioDeviceCreateIOProcIDWithBlock(&pid, device, nil) { _, inInput, inInputTime, outOutput, inOutputTime in
            body(inInput, inInputTime, outOutput, inOutputTime)
        }, "AudioDeviceCreateIOProcIDWithBlock")
        procID = pid
        guard let pid else { throw PassthroughError.coreAudio("no IOProc") }
        try HostHAL.check(AudioDeviceStart(device, pid), "AudioDeviceStart")
        started = true
        let deadline = Date().addingTimeInterval(timeout)
        while render.stats.pointee.cycles == 0 && Date() < deadline { usleep(2_000) }
        if render.stats.pointee.cycles == 0 {
            teardown()
            throw PassthroughError.noAudioCycles(timeout)
        }
    }

    func teardown() {
        if let pid = procID {
            if started { AudioDeviceStop(device, pid) }
            AudioDeviceDestroyIOProcID(device, pid)
            procID = nil
            started = false
        }
        aggregate?.destroy()
    }

    deinit { teardown() }
}

// MARK: - Realtime state

/// Everything the IOProc touches, preallocated.
final class RenderState: @unchecked Sendable {
    struct Stats {
        var cycles = 0
        var loadEWMA = 0.0
        var peakLoad = 0.0
        var late = 0
        var ioDelta = 0.0
    }

    let inCount: Int
    let outCount: Int
    let inChannels: UnsafeMutablePointer<Int>
    let outChannels: UnsafeMutablePointer<Int>
    let insertCount: Int
    let insertFns: UnsafeMutablePointer<InsertRenderCallback.Function>
    let insertCtx: UnsafeMutablePointer<UnsafeMutableRawPointer>
    let insertKeepAlive: [InsertRenderCallback]
    let work: UnsafeMutablePointer<Float>          // [channel][maxFrames]
    let workPtrs: UnsafeMutablePointer<EQChannelPointer>
    let outView: UnsafeMutablePointer<EQChannelPointer>
    let maxFrames: Int
    let controls: UnsafeMutablePointer<PassthroughEngine.RTControls>
    let gainState: UnsafeMutablePointer<Float>
    let rampCoef: Float
    let inMeters: Unmanaged<LevelMeters>
    let outMeters: Unmanaged<LevelMeters>
    let metersKeepAlive: [LevelMeters]
    let stats: UnsafeMutablePointer<Stats>
    let ticksToNanos: Double
    let sampleRate: Double

    init(inputChannels: [Int], outputChannels: [Int], inserts: [AudioInsert],
         controls: UnsafeMutablePointer<PassthroughEngine.RTControls>, inputMeters: LevelMeters, outputMeters: LevelMeters,
         sampleRate: Double, maxFrames: Int, rampSeconds: Double) {
        inCount = inputChannels.count
        outCount = outputChannels.count
        inChannels = .allocate(capacity: inCount); inChannels.initialize(from: inputChannels, count: inCount)
        outChannels = .allocate(capacity: outCount); outChannels.initialize(from: outputChannels, count: outCount)
        insertCount = inserts.count
        let callbacks = inserts.map { $0.makeRenderCallback() }
        insertFns = .allocate(capacity: max(1, callbacks.count))
        insertFns.initialize(from: callbacks.map(\.function), count: callbacks.count)
        insertCtx = .allocate(capacity: max(1, callbacks.count))
        insertCtx.initialize(from: callbacks.map(\.context), count: callbacks.count)
        insertKeepAlive = callbacks
        self.maxFrames = maxFrames
        work = .allocate(capacity: inCount * maxFrames); work.initialize(repeating: 0, count: inCount * maxFrames)
        workPtrs = .allocate(capacity: inCount)
        for c in 0..<inCount { (workPtrs + c).initialize(to: EQChannelPointer(base: work + c * maxFrames, stride: 1)) }
        outView = .allocate(capacity: max(1, outCount))
        outView.initialize(repeating: EQChannelPointer(base: work, stride: 1), count: max(1, outCount))
        self.controls = controls
        gainState = .allocate(capacity: 1); gainState.initialize(to: controls.pointee.muted ? 0 : controls.pointee.gain)
        let rampFrames = max(1, rampSeconds * sampleRate)
        rampCoef = Float(1 - exp(-5 / rampFrames))     // ~99 % of the way in `rampSeconds`
        inMeters = Unmanaged.passUnretained(inputMeters)
        outMeters = Unmanaged.passUnretained(outputMeters)
        metersKeepAlive = [inputMeters, outputMeters]
        stats = .allocate(capacity: 1); stats.initialize(to: Stats())
        var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
        ticksToNanos = Double(tb.numer) / Double(tb.denom)
        self.sampleRate = sampleRate
    }

    deinit {
        inChannels.deallocate(); outChannels.deallocate()
        insertFns.deallocate(); insertCtx.deallocate()
        work.deallocate(); workPtrs.deallocate(); outView.deallocate()
        gainState.deallocate(); stats.deallocate()
    }

    typealias Body = (UnsafePointer<AudioBufferList>, UnsafePointer<AudioTimeStamp>,
                      UnsafeMutablePointer<AudioBufferList>, UnsafePointer<AudioTimeStamp>) -> Void

    /// The IOProc body. Captures `self` unretained: the session destroys the IOProc before releasing it.
    func makeBlock() -> Body {
        let u = Unmanaged.passUnretained(self)
        return { i, it, o, ot in u._withUnsafeGuaranteedRef { $0.cycle(input: i, inputTime: it, output: o, outputTime: ot) } }
    }

    @inline(__always)
    static func channel(_ abl: UnsafeMutableAudioBufferListPointer, _ index: Int) -> (UnsafeMutablePointer<Float>, Int)? {
        var remaining = index
        for b in abl {
            let n = Int(b.mNumberChannels)
            if remaining < n {
                guard let d = b.mData?.assumingMemoryBound(to: Float.self) else { return nil }
                return (d + remaining, n)
            }
            remaining -= n
        }
        return nil
    }

    func cycle(input: UnsafePointer<AudioBufferList>, inputTime: UnsafePointer<AudioTimeStamp>,
               output: UnsafeMutablePointer<AudioBufferList>, outputTime: UnsafePointer<AudioTimeStamp>) {
        let t0 = mach_absolute_time()
        let outList = UnsafeMutableAudioBufferListPointer(output)
        var frames = 0
        for b in outList {
            if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) }
            if frames == 0, b.mNumberChannels > 0 { frames = Int(b.mDataByteSize) / (4 * Int(b.mNumberChannels)) }
        }
        let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        var done = 0
        while done < frames {
            let n = min(maxFrames, frames - done)
            slice(inList, outList, offset: done, frames: n)
            done += n
        }
        let st = stats
        if outputTime.pointee.mFlags.contains(.sampleTimeValid), inputTime.pointee.mFlags.contains(.sampleTimeValid) {
            st.pointee.ioDelta = outputTime.pointee.mSampleTime - inputTime.pointee.mSampleTime
        }
        let elapsed = Double(mach_absolute_time() &- t0) * ticksToNanos
        let period = Double(max(1, frames)) / max(1, sampleRate) * 1e9
        let load = elapsed / period
        st.pointee.cycles &+= 1
        st.pointee.loadEWMA += (load - st.pointee.loadEWMA) * 0.05
        if load > st.pointee.peakLoad { st.pointee.peakLoad = load }
        if load > 1 { st.pointee.late &+= 1 }
    }

    @inline(__always)
    private func slice(_ inList: UnsafeMutableAudioBufferListPointer, _ outList: UnsafeMutableAudioBufferListPointer,
                       offset: Int, frames n: Int) {
        // 1. Gather input channels (missing → silence).
        for c in 0..<inCount {
            let d = work + c * maxFrames
            if let (src, stride) = Self.channel(inList, inChannels[c]) {
                for i in 0..<n { d[i] = src[(offset + i) * stride] }
            } else {
                d.update(repeating: 0, count: n)
            }
        }
        inMeters._withUnsafeGuaranteedRef { m in for c in 0..<inCount { m.accumulate(channel: c, workPtrs[c], frames: n) } }
        // 2. Inserts, in place.
        for k in 0..<insertCount { insertFns[k](insertCtx[k], UnsafeRawPointer(workPtrs), inCount, n) }
        // 3. Gain / mute ramp (same gain on every channel).
        let target: Float = controls.pointee.muted ? 0 : controls.pointee.gain
        var g = gainState.pointee
        if g != target {
            let coef = rampCoef
            for i in 0..<n {
                g += (target - g) * coef
                if abs(target - g) < 1e-6 { g = target }
                for c in 0..<inCount { work[c * maxFrames + i] *= g }
            }
            gainState.pointee = g
        } else if g != 1 {
            for c in 0..<inCount { let d = work + c * maxFrames; for i in 0..<n { d[i] *= g } }
        }
        // 4. Scatter to outputs (output k ← processed channel min(k, inCount − 1)).
        for k in 0..<outCount {
            guard let (dst, stride) = Self.channel(outList, outChannels[k]) else { continue }
            let src = work + min(k, inCount - 1) * maxFrames
            for i in 0..<n { dst[(offset + i) * stride] = src[i] }
            outView[k] = EQChannelPointer(base: src, stride: 1)
        }
        outMeters._withUnsafeGuaranteedRef { m in for k in 0..<outCount { m.accumulate(channel: k, outView[k], frames: n) } }
    }
}

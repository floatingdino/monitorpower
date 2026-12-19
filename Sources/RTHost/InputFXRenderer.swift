import CoreAudio
import Foundation
import RTEngine
import os

// Per-input realtime effects (T27): the realtime core. One `InputFXRenderer` processes every strip of an input
// device in one IO cycle — gather → trim → own chain (bypass crossfade) → meter → mute → sends — and mixes the
// sends into destination buses that are added to the output device's channels. No Core Audio here: the engine
// (`InputFXEngine`) calls the renderer's body from its IOProc, tests call it on plain buffers.

/// Control words of one strip (written by control threads, read by the audio thread; word-sized, never torn).
struct StripControls {
    var trim: Float = 1
    var muted = false
    var fxBypassed = false
    var pan: Float = 0
}

/// Audio-thread ramp state of one strip.
struct StripRT {
    var trim: Float = 1
    var fader: Float = 1
    var bypass: Float = 0
    var pan: Float = 0
}

/// One send's level: `target` written by control threads, `current` by the audio thread.
struct SendLevel {
    var target: Float = 1
    var current: Float = 1
}

/// One strip of one engine: its own chain instance, controls, meters and sends. Created by ``InputFXSession`` (or
/// directly in tests) and handed to an engine/renderer; it outlives renderer programs, so control values and ramp
/// state carry over when strips are added or removed elsewhere.
///
/// **Chain width rule** (documented in docs/host.md): a stereo strip runs its chain at 2 channels. A mono strip runs
/// it at 1 channel (true mono AUs) when every available unit accepts mono; if any unit rejects a 1-channel format,
/// the whole chain runs at 2 channels as *dual mono* — the mono input feeds both chain inputs and the left output is
/// taken (``ChainMode/dualMono``). A mono-only unit in a stereo strip cannot be adapted and passes audio through
/// (`PluginSlot.lastFormatError`).
public final class InputStripProcessor: @unchecked Sendable {
    public enum ChainMode: String, Sendable, Equatable {
        case none, mono, dualMono, stereo
    }

    /// A send as the renderer needs it.
    public struct Send: Equatable, Sendable {
        public var routeID: UUID
        /// 0-based output channels (1 or 2) of the engine's output device.
        public var outputChannels: [Int]
        public var appliesPan: Bool
        public var levelDB: Double
        public var enabled: Bool

        public init(routeID: UUID, outputChannels: [Int], appliesPan: Bool, levelDB: Double = 0, enabled: Bool = true) {
            self.routeID = routeID; self.outputChannels = outputChannels; self.appliesPan = appliesPan
            self.levelDB = levelDB; self.enabled = enabled
        }

        public init(route: InputStripRoute) {
            self.init(routeID: route.id, outputChannels: route.destination.channels, appliesPan: route.destination.appliesPan,
                      levelDB: route.levelDB, enabled: route.enabled)
        }
    }

    public let stripID: UUID
    public let layout: InputStripLayout
    /// The strip's own chain (nil = no plug-ins).
    public let chain: PluginChain?
    /// Post-chain, pre-mute level of the strip (1 or 2 channels).
    public let meters: LevelMeters
    /// Raw input level of the strip's channel(s), before trim and plug-ins ("is anything arriving?").
    public let inputMeters: LevelMeters
    public let sliceFrames: Int

    let controls: UnsafeMutablePointer<StripControls>
    let rt: UnsafeMutablePointer<StripRT>
    let work: UnsafeMutablePointer<Float>
    let dry: UnsafeMutablePointer<Float>
    let workPtrs: UnsafeMutablePointer<EQChannelPointer>

    private let lock = NSLock()
    private var _sends: [Send]
    private var levelWords: [UUID: UnsafeMutablePointer<SendLevel>] = [:]
    private var _chainMode: ChainMode = .none
    private var _preparedRate: Double?
    private var chainCallback: InsertRenderCallback?

    /// - Parameter chain: should be created with `maxChannels ≥ 2` (the default 8) so dual mono is possible.
    public init(stripID: UUID, layout: InputStripLayout, chain: PluginChain? = nil, sends: [Send] = [],
                gainDB: Double = 0, muted: Bool = false, pan: Double = 0, fxBypassed: Bool = false,
                sliceFrames: Int = InputFXRenderer.sliceFrames) {
        self.stripID = stripID
        self.layout = layout
        self.chain = chain
        self.sliceFrames = sliceFrames
        meters = LevelMeters(channels: layout.width)
        inputMeters = LevelMeters(channels: layout.width)
        _sends = sends
        controls = .allocate(capacity: 1)
        let trim = Self.linear(gainDB, lo: -60, hi: 24)
        let p = Float(max(-1, min(1, pan)))
        controls.initialize(to: StripControls(trim: trim, muted: muted, fxBypassed: fxBypassed, pan: p))
        rt = .allocate(capacity: 1)
        rt.initialize(to: StripRT(trim: trim, fader: muted ? 0 : 1, bypass: fxBypassed ? 1 : 0, pan: p))
        work = .allocate(capacity: 2 * sliceFrames); work.initialize(repeating: 0, count: 2 * sliceFrames)
        dry = .allocate(capacity: 2 * sliceFrames); dry.initialize(repeating: 0, count: 2 * sliceFrames)
        workPtrs = .allocate(capacity: 2)
        for c in 0..<2 { (workPtrs + c).initialize(to: EQChannelPointer(base: work + c * sliceFrames, stride: 1)) }
        for s in sends { _ = levelWord(for: s) }
    }

    deinit {
        controls.deallocate(); rt.deallocate(); work.deallocate(); dry.deallocate(); workPtrs.deallocate()
        for (_, p) in levelWords { p.deallocate() }
    }

    static func linear(_ db: Double, lo: Double, hi: Double) -> Float {
        Float(pow(10, min(hi, max(lo, db.isFinite ? db : 0)) / 20))
    }

    // MARK: Chain preparation

    /// The chain width for a strip (pure rule; see the type's documentation).
    public static func chainWidth(stripWidth: Int, monoRejected: Bool) -> Int {
        stripWidth >= 2 ? 2 : (monoRejected ? 2 : 1)
    }

    /// How the chain runs (after ``prepare(sampleRate:)``).
    public var chainMode: ChainMode { lock.withLock { _chainMode } }
    public var preparedSampleRate: Double? { lock.withLock { _preparedRate } }

    /// Prepare the chain for `sampleRate` (control thread; the processor must not be in a running program, or the
    /// stream must be stopped). Picks mono / dual-mono / stereo.
    public func prepare(sampleRate: Double) throws {
        var mode = ChainMode.none
        var cb: InsertRenderCallback?
        if let chain {
            let w = layout.width
            try chain.prepare(format: InsertFormat(sampleRate: sampleRate, channelCount: w), maxFrames: sliceFrames)
            mode = w == 2 ? .stereo : .mono
            if w == 1 {
                let rejected = chain.slots.contains { $0.isAvailable && $0.lastFormatError != nil }
                if Self.chainWidth(stripWidth: 1, monoRejected: rejected) == 2 {
                    try chain.prepare(format: InsertFormat(sampleRate: sampleRate, channelCount: 2), maxFrames: sliceFrames)
                    mode = .dualMono
                }
            }
            cb = chain.makeRenderCallback()
        }
        lock.withLock { _chainMode = mode; _preparedRate = sampleRate; chainCallback = cb }
    }

    /// Callback captured into a renderer program (nil = no chain or not prepared).
    var renderCallback: InsertRenderCallback? { lock.withLock { chainCallback } }

    // MARK: Live controls (any thread)

    /// Input trim before the chain, dB (−60…+24), ramped.
    public var gainDB: Double {
        get { 20 * log10(Double(max(controls.pointee.trim, 1e-10))) }
        set { controls.pointee.trim = Self.linear(newValue, lo: -60, hi: 24) }
    }

    /// Mute after the chain (ramped to exact silence on every send).
    public var isMuted: Bool {
        get { controls.pointee.muted }
        set { controls.pointee.muted = newValue }
    }

    /// Mono pan / stereo balance, −1…+1 (monitor routes only).
    public var pan: Double {
        get { Double(controls.pointee.pan) }
        set { controls.pointee.pan = Float(max(-1, min(1, newValue.isFinite ? newValue : 0))) }
    }

    /// Bypass the whole chain (10 ms crossfade to the dry signal; not rendered while fully bypassed).
    public var isFXBypassed: Bool {
        get { controls.pointee.fxBypassed }
        set { controls.pointee.fxBypassed = newValue }
    }

    /// Added latency of the chain (0 while bypassed or empty), frames at the prepared rate.
    public var latencyFrames: Int {
        guard let chain, !isFXBypassed else { return 0 }
        return chain.latencyFrames
    }

    // MARK: Sends

    public var sends: [Send] { lock.withLock { _sends } }

    /// Replace the send list (control thread). Level/enable changes of existing sends are live; added or removed
    /// sends take effect when the owning renderer rebuilds its program (`InputFXRenderer.setStrips`).
    public func setSends(_ s: [Send]) {
        lock.withLock {
            _sends = s
            for x in s { let w = levelWordLocked(for: x); w.pointee.target = Self.sendTarget(x) }
        }
    }

    /// Change one send's level (live, ramped).
    public func setSendLevel(routeID: UUID, db: Double, enabled: Bool = true) {
        lock.withLock {
            guard let i = _sends.firstIndex(where: { $0.routeID == routeID }) else { return }
            _sends[i].levelDB = db; _sends[i].enabled = enabled
            levelWordLocked(for: _sends[i]).pointee.target = Self.sendTarget(_sends[i])
        }
    }

    static func sendTarget(_ s: Send) -> Float { s.enabled ? linear(s.levelDB, lo: -60, hi: 12) : 0 }

    func levelWord(for s: Send) -> UnsafeMutablePointer<SendLevel> { lock.withLock { levelWordLocked(for: s) } }

    private func levelWordLocked(for s: Send) -> UnsafeMutablePointer<SendLevel> {
        if let w = levelWords[s.routeID] { return w }
        let w = UnsafeMutablePointer<SendLevel>.allocate(capacity: 1)
        let t = Self.sendTarget(s)
        w.initialize(to: SendLevel(target: t, current: t))
        levelWords[s.routeID] = w
        return w
    }
}

// MARK: - Program (immutable, built on a control thread)

struct FXStripRecord {
    var in0: Int
    var in1: Int
    var width: Int
    var work: UnsafeMutablePointer<Float>
    var dry: UnsafeMutablePointer<Float>
    var workPtrs: UnsafeMutablePointer<EQChannelPointer>
    var chainFn: InsertRenderCallback.Function?
    var chainCtx: UnsafeMutableRawPointer?
    var controls: UnsafeMutablePointer<StripControls>
    var rt: UnsafeMutablePointer<StripRT>
    var meters: Unmanaged<LevelMeters>
    var inMeters: Unmanaged<LevelMeters>
    var sendStart: Int
    var sendCount: Int
}

struct FXSendRecord {
    var bus: Int
    var appliesPan: Bool
    var level: UnsafeMutablePointer<SendLevel>
}

struct FXBusRecord {
    var out0: Int
    var out1: Int
    var width: Int
    var buffer: UnsafeMutablePointer<Float>
    var view: UnsafeMutablePointer<EQChannelPointer>
    var meters: Unmanaged<LevelMeters>
}

struct FXProgramData {
    var strips: UnsafeMutablePointer<FXStripRecord>
    var stripCount: Int
    var sends: UnsafeMutablePointer<FXSendRecord>
    var sendCount: Int
    var buses: UnsafeMutablePointer<FXBusRecord>
    var busCount: Int
}

/// Owner of one program's memory and of strong references to everything the audio thread may touch through it.
final class InputFXProgram {
    let data: UnsafeMutablePointer<FXProgramData>
    let processors: [InputStripProcessor]
    let callbacks: [InputRenderCallbackBox]
    let busMeters: [LevelMeters]
    private let busBuffers: [UnsafeMutablePointer<Float>]
    private let busViews: [UnsafeMutablePointer<EQChannelPointer>]

    init(processors: [InputStripProcessor], inputOffset: Int, sliceFrames: Int, busMeters meterFor: ([Int]) -> LevelMeters) {
        self.processors = processors
        var busKeys: [[Int]] = []
        var sendRecs: [(bus: Int, pan: Bool, level: UnsafeMutablePointer<SendLevel>)] = []
        var stripRecs: [FXStripRecord] = []
        var cbs: [InputRenderCallbackBox] = []
        for p in processors {
            let start = sendRecs.count
            for s in p.sends where !s.outputChannels.isEmpty {
                let key = Array(s.outputChannels.prefix(2))
                let b: Int
                if let i = busKeys.firstIndex(of: key) { b = i } else { busKeys.append(key); b = busKeys.count - 1 }
                sendRecs.append((b, s.appliesPan, p.levelWord(for: s)))
            }
            let cb = p.renderCallback
            if let cb { cbs.append(InputRenderCallbackBox(cb)) }
            let ch = p.layout.channels
            stripRecs.append(FXStripRecord(in0: ch[0] + inputOffset, in1: ch.count > 1 ? ch[1] + inputOffset : -1, width: ch.count,
                                           work: p.work, dry: p.dry, workPtrs: p.workPtrs,
                                           chainFn: cb?.function, chainCtx: cb?.context,
                                           controls: p.controls, rt: p.rt, meters: Unmanaged.passUnretained(p.meters),
                                           inMeters: Unmanaged.passUnretained(p.inputMeters),
                                           sendStart: start, sendCount: sendRecs.count - start))
        }
        callbacks = cbs
        let strips = UnsafeMutablePointer<FXStripRecord>.allocate(capacity: max(1, stripRecs.count))
        strips.initialize(from: stripRecs, count: stripRecs.count)
        let sends = UnsafeMutablePointer<FXSendRecord>.allocate(capacity: max(1, sendRecs.count))
        for (i, s) in sendRecs.enumerated() { (sends + i).initialize(to: FXSendRecord(bus: s.bus, appliesPan: s.pan, level: s.level)) }
        var meters: [LevelMeters] = []
        var bufs: [UnsafeMutablePointer<Float>] = []
        var views: [UnsafeMutablePointer<EQChannelPointer>] = []
        let buses = UnsafeMutablePointer<FXBusRecord>.allocate(capacity: max(1, busKeys.count))
        for (i, k) in busKeys.enumerated() {
            let m = meterFor(k)
            let buf = UnsafeMutablePointer<Float>.allocate(capacity: 2 * sliceFrames)
            buf.initialize(repeating: 0, count: 2 * sliceFrames)
            let view = UnsafeMutablePointer<EQChannelPointer>.allocate(capacity: 2)
            for c in 0..<2 { (view + c).initialize(to: EQChannelPointer(base: buf + c * sliceFrames, stride: 1)) }
            meters.append(m); bufs.append(buf); views.append(view)
            (buses + i).initialize(to: FXBusRecord(out0: k[0], out1: k.count > 1 ? k[1] : -1, width: k.count, buffer: buf,
                                                   view: view, meters: Unmanaged.passUnretained(m)))
        }
        busMeters = meters
        busBuffers = bufs
        busViews = views
        data = .allocate(capacity: 1)
        data.initialize(to: FXProgramData(strips: strips, stripCount: stripRecs.count, sends: sends, sendCount: sendRecs.count,
                                          buses: buses, busCount: busKeys.count))
    }

    deinit {
        data.pointee.strips.deallocate()
        data.pointee.sends.deallocate()
        data.pointee.buses.deallocate()
        data.deallocate()
        busBuffers.forEach { $0.deallocate() }
        busViews.forEach { $0.deallocate() }
    }
}

/// Keeps an `InputRenderCallback`'s owner alive for a program.
final class InputRenderCallbackBox {
    let callback: InsertRenderCallback
    init(_ c: InsertRenderCallback) { callback = c }
}

struct FXMailbox {
    var pending: UnsafeMutablePointer<FXProgramData>?
    var hasPending = false
    var current: UnsafeMutablePointer<FXProgramData>?
}

// MARK: - Renderer

/// Processes all strips of one input device for one output device in a single IO cycle.
///
/// Per strip and slice: gather its input channel(s) (missing → silence) → trim (one-pole ramp) → its own chain, in
/// place (bypass = 10 ms linear crossfade to the dry copy, then the chain is skipped) → strip meter (post-chain,
/// pre-mute) → mute (one-pole ramp to exact zero) → each send, linearly interpolated across the slice from the
/// previous to the current level × pan coefficients, summed into a destination bus (one per distinct output channel
/// set). Buses are then *added* to the output channels (other channels of the device are silence) through the
/// master-mute ramp, and metered.
///
/// Pan law: mono strip → stereo monitor bus: constant power, `L = cos θ`, `R = sin θ`, `θ = (pan + 1)·π/4` (−3 dB
/// each side in the centre). Stereo strip → stereo monitor bus: linear balance, `L·min(1, 1 − pan)`,
/// `R·min(1, 1 + pan)` (unity in the centre). Sidetone / processed-mic sends ignore pan: mono → both channels at
/// unity, stereo → as is. Any strip → a 1-channel bus: mono as is, stereo `(L + R)/2`.
///
/// Reconfiguration (strips added/removed/regrouped, sends added/removed) builds an immutable program on the calling
/// thread and hands it over through a try-locked mailbox exactly like ``PluginChain`` (the audio thread never blocks
/// and never frees). Everything on the audio thread is preallocated: no allocation, locks, ObjC or ARC
/// (probed in `InputFXTests`).
public final class InputFXRenderer: @unchecked Sendable {
    /// Largest slice processed at once (longer IO buffers are split); processors and chains are sized for it.
    public static let sliceFrames = 1024

    struct Stats {
        var cycles = 0
        var loadEWMA = 0.0
        var peakLoad = 0.0
        var late = 0
        var ioDelta = 0.0
    }

    public let sampleRate: Double
    public let sliceFrames: Int
    /// Index of the input device's first channel in the IO buffer list (aggregates put the output device first).
    public let inputChannelOffset: Int

    private let control = NSLock()
    private var live: InputFXProgram?
    private var retired: [InputFXProgram] = []
    private var meterPool: [[Int]: LevelMeters] = [:]
    private var _processors: [InputStripProcessor] = []

    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private let mailbox: UnsafeMutablePointer<FXMailbox>
    private let rtCurrent: UnsafeMutablePointer<UnsafeMutablePointer<FXProgramData>?>
    private let master: UnsafeMutablePointer<(muted: Bool, gain: Float)>
    private let masterRamp: UnsafeMutablePointer<Float>
    let stats: UnsafeMutablePointer<Stats>
    private let rampCoef: Float
    private let bypassStep: Float
    private let ticksToNanos: Double

    public init(sampleRate: Double, inputChannelOffset: Int = 0, sliceFrames: Int = InputFXRenderer.sliceFrames,
                rampSeconds: Double = 0.01) {
        self.sampleRate = sampleRate
        self.sliceFrames = sliceFrames
        self.inputChannelOffset = inputChannelOffset
        lock = .allocate(capacity: 1); lock.initialize(to: os_unfair_lock())
        mailbox = .allocate(capacity: 1); mailbox.initialize(to: FXMailbox())
        rtCurrent = .allocate(capacity: 1); rtCurrent.initialize(to: nil)
        master = .allocate(capacity: 1); master.initialize(to: (false, 1))
        masterRamp = .allocate(capacity: sliceFrames); masterRamp.initialize(repeating: 1, count: sliceFrames)
        stats = .allocate(capacity: 1); stats.initialize(to: Stats())
        let rampFrames = max(1, rampSeconds * sampleRate)
        rampCoef = Float(1 - exp(-5 / rampFrames))
        bypassStep = Float(1 / rampFrames)
        var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
        ticksToNanos = Double(tb.numer) / Double(tb.denom)
    }

    deinit {
        lock.deallocate(); mailbox.deallocate(); rtCurrent.deallocate(); master.deallocate()
        masterRamp.deallocate(); stats.deallocate()
    }

    /// Mute every bus (ramped). Used by the engine's safety auto-mute. Any thread.
    public var isMuted: Bool {
        get { master.pointee.muted }
        set { master.pointee.muted = newValue }
    }

    /// The strips in the current program.
    public var processors: [InputStripProcessor] { control.withLock { _processors } }

    /// Level of the destination bus on `outputChannels` (nil when no send uses it).
    public func busMeters(outputChannels: [Int]) -> LevelMeters? { control.withLock { meterPool[outputChannels] } }

    /// Install a new set of strips (control thread; safe while audio runs). Every processor must already be
    /// prepared for ``sampleRate`` (``InputStripProcessor/prepare(sampleRate:)``).
    public func setStrips(_ processors: [InputStripProcessor]) {
        control.lock(); defer { control.unlock() }
        _processors = processors
        let p = InputFXProgram(processors: processors, inputOffset: inputChannelOffset, sliceFrames: sliceFrames) { key in
            if let m = meterPool[key] { return m }
            let m = LevelMeters(channels: key.count)
            meterPool[key] = m
            return m
        }
        if let old = live { retired.append(old) }
        live = p
        os_unfair_lock_lock(lock)
        mailbox.pointee.pending = p.data
        mailbox.pointee.hasPending = true
        os_unfair_lock_unlock(lock)
        collectLocked()
    }

    /// Release programs the audio thread has moved past.
    public func collectRetiredPrograms() { control.withLock { collectLocked() } }

    var retiredProgramCount: Int { control.withLock { retired.count } }

    private func collectLocked() {
        os_unfair_lock_lock(lock)
        let cur = mailbox.pointee.current
        let pend = mailbox.pointee.hasPending ? mailbox.pointee.pending : nil
        retired.removeAll { $0.data != cur && $0.data != pend }
        os_unfair_lock_unlock(lock)
    }

    @inline(__always)
    private func syncMailbox() {
        guard os_unfair_lock_trylock(lock) else { return }
        if mailbox.pointee.hasPending {
            rtCurrent.pointee = mailbox.pointee.pending
            mailbox.pointee.current = mailbox.pointee.pending
            mailbox.pointee.hasPending = false
            mailbox.pointee.pending = nil
        }
        os_unfair_lock_unlock(lock)
    }

    // MARK: Audio thread

    typealias Body = (UnsafePointer<AudioBufferList>, UnsafePointer<AudioTimeStamp>,
                      UnsafeMutablePointer<AudioBufferList>, UnsafePointer<AudioTimeStamp>) -> Void

    /// The IOProc body. Captures `self` unretained: the engine destroys the IOProc before releasing the renderer.
    func makeBlock() -> Body {
        let u = Unmanaged.passUnretained(self)
        return { i, it, o, ot in u._withUnsafeGuaranteedRef { $0.cycle(input: i, inputTime: it, output: o, outputTime: ot) } }
    }

    /// One IO cycle on device-style buffer lists (any interleaving). The output list is fully written.
    public func cycle(input: UnsafePointer<AudioBufferList>, inputTime: UnsafePointer<AudioTimeStamp>,
                      output: UnsafeMutablePointer<AudioBufferList>, outputTime: UnsafePointer<AudioTimeStamp>) {
        let t0 = mach_absolute_time()
        syncMailbox()
        let outList = UnsafeMutableAudioBufferListPointer(output)
        var frames = 0
        for b in outList {
            if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) }
            if frames == 0, b.mNumberChannels > 0 { frames = Int(b.mDataByteSize) / (4 * Int(b.mNumberChannels)) }
        }
        let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        if let prog = rtCurrent.pointee {
            var done = 0
            while done < frames {
                let n = min(sliceFrames, frames - done)
                slice(prog.pointee, inList, outList, offset: done, frames: n)
                done += n
            }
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
    private func slice(_ prog: FXProgramData, _ inList: UnsafeMutableAudioBufferListPointer,
                       _ outList: UnsafeMutableAudioBufferListPointer, offset: Int, frames n: Int) {
        let plane = sliceFrames
        // Clear only the frames and channels this slice uses (not whole 1024-frame planes: at 64-frame IO that was
        // most of the renderer's cost).
        for b in 0..<prog.busCount {
            let bus = prog.buses[b]
            for c in 0..<bus.width { (bus.buffer + c * plane).update(repeating: 0, count: n) }
        }
        for k in 0..<prog.stripCount { strip(prog.strips[k], prog, inList, offset: offset, frames: n) }
        // Master mute ramp (shared by every bus).
        let target: Float = master.pointee.muted ? 0 : 1
        var g = master.pointee.gain
        let coef = rampCoef
        for i in 0..<n {
            if g != target { g += (target - g) * coef; if abs(target - g) < 1e-6 { g = target } }
            masterRamp[i] = g
        }
        master.pointee.gain = g
        // Buses → output (added; overlapping channel sets sum).
        for b in 0..<prog.busCount {
            let bus = prog.buses[b]
            for c in 0..<bus.width {
                let src = bus.buffer + c * plane
                for i in 0..<n { src[i] *= masterRamp[i] }
                guard let (dst, stride) = RenderState.channel(outList, c == 0 ? bus.out0 : bus.out1) else { continue }
                for i in 0..<n { dst[(offset + i) * stride] += src[i] }
            }
            bus.meters._withUnsafeGuaranteedRef { m in for c in 0..<bus.width { m.accumulate(channel: c, bus.view[c], frames: n) } }
        }
    }

    @inline(__always)
    private func strip(_ s: FXStripRecord, _ prog: FXProgramData, _ inList: UnsafeMutableAudioBufferListPointer,
                       offset: Int, frames n: Int) {
        let plane = sliceFrames
        let w = s.width
        // 1. Gather.
        for c in 0..<w {
            let d = s.work + c * plane
            if let (src, stride) = RenderState.channel(inList, c == 0 ? s.in0 : s.in1) {
                for i in 0..<n { d[i] = src[(offset + i) * stride] }
            } else {
                d.update(repeating: 0, count: n)
            }
        }
        s.inMeters._withUnsafeGuaranteedRef { m in for c in 0..<w { m.accumulate(channel: c, s.workPtrs[c], frames: n) } }
        let ctl = s.controls.pointee
        let rt = s.rt
        // 2. Trim.
        var g = rt.pointee.trim
        if g != ctl.trim {
            let coef = rampCoef
            for i in 0..<n {
                g += (ctl.trim - g) * coef
                if abs(ctl.trim - g) < 1e-7 { g = ctl.trim }
                for c in 0..<w { s.work[c * plane + i] *= g }
            }
            rt.pointee.trim = g
        } else if g != 1 {
            for c in 0..<w { let d = s.work + c * plane; for i in 0..<n { d[i] *= g } }
        }
        // 3. Own chain with bypass crossfade.
        if let fn = s.chainFn, let ctx = s.chainCtx {
            let target: Float = ctl.fxBypassed ? 1 : 0
            let b0 = rt.pointee.bypass
            if !(b0 >= 1 && target >= 1) {
                let crossfade = b0 > 0 || target > 0
                if crossfade { for c in 0..<w { (s.dry + c * plane).update(from: s.work + c * plane, count: n) } }
                fn(ctx, UnsafeRawPointer(s.workPtrs), w, n)
                if crossfade {
                    var b = b0
                    let step = bypassStep
                    for c in 0..<w {
                        let d = s.work + c * plane, x = s.dry + c * plane
                        b = b0
                        for i in 0..<n {
                            b = target > b ? min(target, b + step) : max(target, b - step)
                            if b > 0 { d[i] += (x[i] - d[i]) * b }
                        }
                    }
                    rt.pointee.bypass = b
                }
            }
        }
        // 4. Meter (post-chain, pre-mute).
        s.meters._withUnsafeGuaranteedRef { m in for c in 0..<w { m.accumulate(channel: c, s.workPtrs[c], frames: n) } }
        // 5. Mute.
        let fTarget: Float = ctl.muted ? 0 : 1
        var f = rt.pointee.fader
        if f != fTarget {
            let coef = rampCoef
            for i in 0..<n {
                f += (fTarget - f) * coef
                if abs(fTarget - f) < 1e-6 { f = fTarget }
                for c in 0..<w { s.work[c * plane + i] *= f }
            }
            rt.pointee.fader = f
        } else if f == 0 {
            return   // muted: nothing to send (send levels keep their last value; they ramp on the next unmuted slice)
        }
        // 6. Sends.
        let p0 = rt.pointee.pan, p1 = ctl.pan
        rt.pointee.pan = p1
        let inv = 1 / Float(n)
        let l = s.work, r = s.work + plane
        for k in 0..<s.sendCount {
            let send = prog.sends[s.sendStart + k]
            let lv = send.level
            let a0 = lv.pointee.current, a1 = lv.pointee.target
            lv.pointee.current = a1
            if a0 == 0 && a1 == 0 { continue }
            let bus = prog.buses[send.bus]
            let bl = bus.buffer, br = bus.buffer + plane
            if bus.width == 1 {
                let src: UnsafeMutablePointer<Float> = l
                for i in 0..<n {
                    let a = a0 + (a1 - a0) * Float(i + 1) * inv
                    bl[i] += (w == 1 ? src[i] : 0.5 * (l[i] + r[i])) * a
                }
                continue
            }
            // Per-output coefficients at the slice start (x0) and end (x1).
            var cl0 = a0, cr0 = a0, cl1 = a1, cr1 = a1
            if send.appliesPan {
                if w == 1 {
                    let t0 = (p0 + 1) * .pi / 4, t1 = (p1 + 1) * .pi / 4
                    cl0 *= cos(t0); cr0 *= sin(t0); cl1 *= cos(t1); cr1 *= sin(t1)
                } else {
                    cl0 *= min(1, 1 - p0); cr0 *= min(1, 1 + p0); cl1 *= min(1, 1 - p1); cr1 *= min(1, 1 + p1)
                }
            }
            let srcR = w == 1 ? l : r
            if cl0 == cl1 && cr0 == cr1 {
                for i in 0..<n { bl[i] += l[i] * cl1; br[i] += srcR[i] * cr1 }
            } else {
                let dl = (cl1 - cl0) * inv, dr = (cr1 - cr0) * inv
                for i in 0..<n {
                    let t = Float(i + 1)
                    bl[i] += l[i] * (cl0 + dl * t)
                    br[i] += srcR[i] * (cr0 + dr * t)
                }
            }
        }
    }

    // MARK: Offline helper (tests; allocates)

    /// Runs the renderer offline on planar input channels (device channel order) and returns `outputChannels` planar
    /// output channels. Feeds `block`-frame cycles through interleaved buffer lists like a device would.
    public func renderOffline(input: [[Float]], outputChannels: Int, block: Int = 256) -> [[Float]] {
        let frames = input.first?.count ?? 0
        let inCh = max(1, input.count)
        var out = [[Float]](repeating: [Float](repeating: 0, count: frames), count: outputChannels)
        let inData = UnsafeMutablePointer<Float>.allocate(capacity: inCh * block); defer { inData.deallocate() }
        let outData = UnsafeMutablePointer<Float>.allocate(capacity: max(1, outputChannels) * block); defer { outData.deallocate() }
        var tin = AudioTimeStamp(); tin.mFlags = .sampleTimeValid
        var tout = AudioTimeStamp(); tout.mFlags = .sampleTimeValid
        var done = 0
        while done < frames {
            let n = min(block, frames - done)
            for i in 0..<n { for c in 0..<inCh { inData[i * inCh + c] = c < input.count ? input[c][done + i] : 0 } }
            var inABL = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: UInt32(inCh),
                                                                                  mDataByteSize: UInt32(4 * inCh * n), mData: inData))
            var outABL = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: UInt32(max(1, outputChannels)),
                                                                                   mDataByteSize: UInt32(4 * max(1, outputChannels) * n), mData: outData))
            tin.mSampleTime = Double(done); tout.mSampleTime = Double(done)
            cycle(input: &inABL, inputTime: &tin, output: &outABL, outputTime: &tout)
            for i in 0..<n { for c in 0..<outputChannels { out[c][done + i] = outData[i * outputChannels + c] } }
            done += n
        }
        return out
    }
}

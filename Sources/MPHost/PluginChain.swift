import AVFoundation
import AudioToolbox
import Foundation
import MPEngine
import os

/// Per-slot data the audio thread reads (plain values and raw pointers only).
struct SlotRecord {
    var invoke: RenderInvoke?
    var block: UnsafeRawPointer?
    var controls: UnsafeMutablePointer<SlotControls>
    var rt: UnsafeMutablePointer<SlotRT>
    var ring: UnsafeMutablePointer<Float>?
    var active: Bool
}

/// An immutable render program: the ordered slot records. Built on the control thread.
struct ProgramData {
    var records: UnsafeMutablePointer<SlotRecord>
    var count: Int
}

/// Owner of one ``ProgramData`` (control side). Retains the slots so their units, blocks and control memory
/// outlive any audio-thread use; freed only by the control thread after the audio thread has moved on.
final class ChainProgram {
    let data: UnsafeMutablePointer<ProgramData>
    let slots: [PluginSlot]

    init(slots: [PluginSlot]) {
        self.slots = slots
        let recs = UnsafeMutablePointer<SlotRecord>.allocate(capacity: max(1, slots.count))
        for (i, s) in slots.enumerated() {
            let block = s.renderBlock.map { UnsafeRawPointer($0.toOpaque()) }
            (recs + i).initialize(to: SlotRecord(invoke: block.map(BlockABI.renderInvoke(of:)), block: block,
                                                 controls: s.controls, rt: s.rt, ring: s.ring,
                                                 active: block != nil && s.preparedFormat != nil))
        }
        data = .allocate(capacity: 1)
        data.initialize(to: ProgramData(records: recs, count: slots.count))
    }

    deinit {
        data.pointee.records.deallocate()
        data.deallocate()
    }
}

struct ChainMailbox {
    var pending: UnsafeMutablePointer<ProgramData>?
    var hasPending = false
    var current: UnsafeMutablePointer<ProgramData>?
}

/// Context of the hand-built pull-input block: where the current slot reads its input.
struct PullContext {
    var source: UnsafeMutablePointer<Float>
    var channels: Int
    var stride: Int     // distance between channel planes (maxFrames)
}

private let chainPullInvoke: PullInvoke = { block, _, _, frames, _, abl in
    let ctx = BlockABI.context(of: block).assumingMemoryBound(to: PullContext.self)
    let src = ctx.pointee.source
    let chans = ctx.pointee.channels
    let plane = ctx.pointee.stride
    let list = UnsafeMutableAudioBufferListPointer(abl)
    let bytes = Int(frames) * MemoryLayout<Float>.size
    for i in 0..<list.count {
        let p = src + min(i, chans - 1) * plane
        if let d = list[i].mData {
            memcpy(d, p, min(bytes, Int(list[i].mDataByteSize)))
        } else {
            list[i].mData = UnsafeMutableRawPointer(p)
            list[i].mDataByteSize = UInt32(bytes)
        }
    }
    return noErr
}

/// An ordered chain of effect Audio Units with per-slot bypass and wet/dry, rendered in place.
///
/// **Render path (audio thread).** ``process(_:channelCount:frameCount:)`` copies the caller's (possibly
/// interleaved) channels into a preallocated planar buffer, then calls each active slot's raw `renderBlock`
/// through its C invoke pointer (see `BlockABI.swift`) with a hand-built pull-input block that serves the previous
/// slot's output, ping-ponging between two buffers, and copies the result back. Everything it touches was
/// allocated in ``prepare(format:maxFrames:)``; there is no allocation, no blocking lock, no ObjC message send and
/// no Swift ARC on that thread (probed in `MPHostTests`).
///
/// **Reconfiguration without blocking.** Every edit (add/insert/remove/move/replace) builds a new immutable
/// program on the calling thread and posts it to a one-word mailbox. At the start of each cycle the audio thread
/// `os_unfair_lock_trylock`s the mailbox (never blocks; on contention it keeps the current program for one more
/// cycle) and adopts the pending program. Old programs (and with them removed slots and their units) are released
/// by the control thread on the next edit or ``collectRetiredPrograms()``, and only once the audio thread has
/// adopted something newer — so nothing is freed on, or out from under, the audio thread. Bypass and wet/dry are
/// per-slot words read every cycle (no program swap).
///
/// **Formats.** All slots run at the chain's ``format`` (planar Float32, 1…``maxChannels`` channels). A unit that
/// rejects the format stays in the chain but passes audio through (``PluginSlot/lastFormatError``). A sample-rate
/// or channel change goes through ``prepare(format:maxFrames:)`` with the stream stopped; it reallocates every
/// unit's render resources.
public final class PluginChain: AudioInsert, @unchecked Sendable {
    /// Highest channel count the chain can be prepared for.
    public let maxChannels: Int
    /// Loading policy used by ``addPlugin(_:at:)`` and ``restore(_:policy:format:maxFrames:)``.
    public let loadingPolicy: PluginLoadingPolicy
    /// Bypass/mix ramp length in seconds.
    public let rampSeconds: Double

    private let control = NSLock()
    private var _slots: [PluginSlot] = []
    private var _format: InsertFormat
    private var _maxFrames: Int
    private var retired: [ChainProgram] = []
    private var live: ChainProgram?

    // Realtime memory.
    private var bufA: UnsafeMutablePointer<Float>
    private var bufB: UnsafeMutablePointer<Float>
    private let abl: UnsafeMutablePointer<AudioBufferList>
    private let pullContext: UnsafeMutablePointer<PullContext>
    private let pullBlock: UnsafeMutablePointer<HandBuiltBlock>
    private let timestamp: UnsafeMutablePointer<AudioTimeStamp>
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private let mailbox: UnsafeMutablePointer<ChainMailbox>
    private let rtCurrent: UnsafeMutablePointer<UnsafeMutablePointer<ProgramData>?>
    private let rtParams: UnsafeMutablePointer<(channels: Int, maxFrames: Int, rampStep: Float)>

    /// - Parameters:
    ///   - format: initial format (call ``prepare(format:maxFrames:)`` to change it).
    ///   - maxFrames: largest slice handed to a unit (longer callbacks are split).
    ///   - maxChannels: capacity of the planar buffers.
    public init(format: InsertFormat = InsertFormat(sampleRate: 48_000, channelCount: 2), maxFrames: Int = 1024,
                maxChannels: Int = 8, loadingPolicy: PluginLoadingPolicy = .default, rampSeconds: Double = 0.01) {
        precondition(format.channelCount >= 1 && format.channelCount <= maxChannels && maxFrames >= 16)
        self.maxChannels = maxChannels
        self.loadingPolicy = loadingPolicy
        self.rampSeconds = rampSeconds
        _format = format
        _maxFrames = maxFrames
        bufA = .allocate(capacity: maxChannels * maxFrames); bufA.initialize(repeating: 0, count: maxChannels * maxFrames)
        bufB = .allocate(capacity: maxChannels * maxFrames); bufB.initialize(repeating: 0, count: maxChannels * maxFrames)
        let ablSize = MemoryLayout<AudioBufferList>.size + max(0, maxChannels - 1) * MemoryLayout<AudioBuffer>.stride
        abl = UnsafeMutableRawPointer.allocate(byteCount: ablSize, alignment: MemoryLayout<AudioBufferList>.alignment)
            .bindMemory(to: AudioBufferList.self, capacity: 1)
        abl.pointee.mNumberBuffers = UInt32(maxChannels)
        pullContext = .allocate(capacity: 1)
        pullContext.initialize(to: PullContext(source: bufA, channels: format.channelCount, stride: maxFrames))
        pullBlock = BlockABI.makeBlock(invoke: chainPullInvoke, context: UnsafeMutableRawPointer(pullContext))
        timestamp = .allocate(capacity: 1)
        var ts = AudioTimeStamp(); ts.mFlags = .sampleTimeValid
        timestamp.initialize(to: ts)
        lock = .allocate(capacity: 1); lock.initialize(to: os_unfair_lock())
        mailbox = .allocate(capacity: 1); mailbox.initialize(to: ChainMailbox())
        rtCurrent = .allocate(capacity: 1); rtCurrent.initialize(to: nil)
        rtParams = .allocate(capacity: 1)
        rtParams.initialize(to: (format.channelCount, maxFrames, Self.step(rampSeconds, format.sampleRate)))
        publish(slots: [])
    }

    deinit {
        bufA.deallocate(); bufB.deallocate()
        UnsafeMutableRawPointer(abl).deallocate()
        pullBlock.deallocate(); pullContext.deallocate()
        timestamp.deallocate(); lock.deallocate(); mailbox.deallocate(); rtCurrent.deallocate(); rtParams.deallocate()
    }

    private static func step(_ seconds: Double, _ rate: Double) -> Float {
        let frames = seconds * rate
        return frames >= 1 ? Float(1 / frames) : 1
    }

    // MARK: Inspection

    /// Slots in processing order.
    public var slots: [PluginSlot] { control.withLock { _slots } }
    /// Current stream format.
    public var format: InsertFormat { control.withLock { _format } }
    /// Largest slice per unit call.
    public var maxFrames: Int { control.withLock { _maxFrames } }

    /// Sum of the latencies of available, prepared, non-bypassed slots, in frames at ``format``.
    public var latencyFrames: Int {
        let (s, f) = control.withLock { (_slots, _format) }
        return s.filter { $0.isAvailable && !$0.isBypassed && $0.preparedFormat != nil }
            .reduce(0) { $0 + $1.latencyFrames(sampleRate: f.sampleRate) }
    }

    /// Latency in seconds.
    public var latencySeconds: Double { Double(latencyFrames) / format.sampleRate }

    /// Sum of the slots' tails (worst-case ring-out after input stops; for flushing offline renders).
    public var tailSeconds: Double { slots.filter { $0.isAvailable && !$0.isBypassed }.reduce(0) { $0 + $1.tailSeconds } }

    /// Slot by id.
    public func slot(id: UUID) -> PluginSlot? { slots.first { $0.id == id } }

    // MARK: Editing (control thread; safe while audio runs)

    /// Load `identifier` (per ``loadingPolicy``), prepare it for the current format and insert it.
    @discardableResult
    public func addPlugin(_ identifier: PluginIdentifier, at index: Int? = nil) async throws -> PluginSlot {
        let slot = try await PluginSlot.load(identifier, policy: loadingPolicy)
        try insert(slot, at: index)
        return slot
    }

    /// Blocking ``addPlugin(_:at:)`` (not on an app's main thread).
    @discardableResult
    public func addPluginSync(_ identifier: PluginIdentifier, at index: Int? = nil) throws -> PluginSlot {
        let slot = try PluginSlot.loadSync(identifier, policy: loadingPolicy)
        try insert(slot, at: index)
        return slot
    }

    /// Insert an existing slot (appends when `index` is nil). The slot is prepared for the chain's format first.
    public func insert(_ slot: PluginSlot, at index: Int? = nil) throws {
        control.lock(); defer { control.unlock() }
        let i = index ?? _slots.count
        guard i >= 0 && i <= _slots.count else { throw PluginHostError.invalidIndex(i) }
        guard !_slots.contains(where: { $0 === slot || $0.id == slot.id }) else { throw PluginHostError.duplicateSlot(slot.id) }
        if slot.preparedFormat != _format { slot.prepare(format: _format, maxFrames: _maxFrames) }
        var s = _slots
        s.insert(slot, at: i)
        publishLocked(slots: s)
    }

    /// Remove and return the slot at `index`. Its unit is released off the audio thread once unused.
    @discardableResult
    public func remove(at index: Int) throws -> PluginSlot {
        control.lock(); defer { control.unlock() }
        guard _slots.indices.contains(index) else { throw PluginHostError.invalidIndex(index) }
        var s = _slots
        let removed = s.remove(at: index)
        publishLocked(slots: s)
        return removed
    }

    /// Remove a slot by id (no-op when absent).
    public func remove(id: UUID) {
        control.lock(); defer { control.unlock() }
        publishLocked(slots: _slots.filter { $0.id != id })
    }

    /// Move a slot (reorder). Units keep their state.
    public func move(from source: Int, to destination: Int) throws {
        control.lock(); defer { control.unlock() }
        guard _slots.indices.contains(source), destination >= 0, destination < _slots.count else {
            throw PluginHostError.invalidIndex(_slots.indices.contains(source) ? destination : source)
        }
        var s = _slots
        let x = s.remove(at: source)
        s.insert(x, at: destination)
        publishLocked(slots: s)
    }

    /// Replace the whole chain atomically.
    public func replaceAll(with slots: [PluginSlot]) {
        control.lock(); defer { control.unlock() }
        for s in slots where s.preparedFormat != _format { s.prepare(format: _format, maxFrames: _maxFrames) }
        publishLocked(slots: slots)
    }

    /// Release programs the audio thread no longer references (also happens on every edit).
    public func collectRetiredPrograms() {
        control.lock(); defer { control.unlock() }
        collectLocked()
    }

    /// Programs not yet released (diagnostics/tests).
    var retiredProgramCount: Int { control.withLock { retired.count } }

    private func publish(slots: [PluginSlot]) {
        control.lock(); defer { control.unlock() }
        publishLocked(slots: slots)
    }

    private func publishLocked(slots: [PluginSlot]) {
        _slots = slots
        let p = ChainProgram(slots: slots)
        if let old = live { retired.append(old) }
        live = p
        os_unfair_lock_lock(lock)
        mailbox.pointee.pending = p.data
        mailbox.pointee.hasPending = true
        os_unfair_lock_unlock(lock)
        collectLocked()
    }

    private func collectLocked() {
        os_unfair_lock_lock(lock)
        let cur = mailbox.pointee.current
        let pend = mailbox.pointee.hasPending ? mailbox.pointee.pending : nil
        retired.removeAll { $0.data != cur && $0.data != pend }
        os_unfair_lock_unlock(lock)
    }

    // MARK: AudioInsert

    /// Configure every slot for `format` (reallocates render resources). **Call with the stream stopped.**
    public func prepare(format: InsertFormat, maxFrames: Int) throws {
        guard format.channelCount >= 1, format.channelCount <= maxChannels, format.sampleRate > 0, maxFrames >= 1 else {
            throw PluginHostError.invalidFormat("\(format.channelCount) ch @ \(format.sampleRate) Hz (max \(maxChannels) ch)")
        }
        control.lock(); defer { control.unlock() }
        let frames = max(16, maxFrames)
        if frames > _maxFrames {
            bufA.deallocate(); bufB.deallocate()
            bufA = .allocate(capacity: maxChannels * frames); bufA.initialize(repeating: 0, count: maxChannels * frames)
            bufB = .allocate(capacity: maxChannels * frames); bufB.initialize(repeating: 0, count: maxChannels * frames)
            _maxFrames = frames
        }
        _format = format
        pullContext.pointee = PullContext(source: bufA, channels: format.channelCount, stride: _maxFrames)
        rtParams.pointee = (format.channelCount, _maxFrames, Self.step(rampSeconds, format.sampleRate))
        timestamp.pointee.mSampleTime = 0
        for s in _slots { s.prepare(format: format, maxFrames: _maxFrames) }
        // Stream is stopped: install the rebuilt program directly.
        let p = ChainProgram(slots: _slots)
        if let old = live { retired.append(old) }
        live = p
        os_unfair_lock_lock(lock)
        mailbox.pointee.pending = p.data
        mailbox.pointee.hasPending = true
        os_unfair_lock_unlock(lock)
        collectLocked()
    }

    /// Reset every unit's DSP state (control thread).
    public func reset() {
        for s in slots { s.resetUnit() }
    }

    /// Direct (non-boxed) C callback into ``process(_:channelCount:frameCount:)``.
    public func makeRenderCallback() -> InsertRenderCallback {
        InsertRenderCallback(context: Unmanaged.passUnretained(self).toOpaque(), function: { ctx, ch, n, f in
            let p = ch.assumingMemoryBound(to: EQChannelPointer.self)
            Unmanaged<PluginChain>.fromOpaque(ctx)._withUnsafeGuaranteedRef { $0.process(p, channelCount: n, frameCount: f) }
        }, owner: self)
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

    /// Render in place (audio thread). Channels beyond the prepared count are left untouched; if fewer channels
    /// are passed than prepared, the last one feeds the missing chain inputs.
    public func process(_ channels: UnsafePointer<EQChannelPointer>, channelCount: Int, frameCount: Int) {
        syncMailbox()
        guard let prog = rtCurrent.pointee, prog.pointee.count > 0, channelCount > 0, frameCount > 0 else { return }
        let params = rtParams.pointee
        var done = 0
        while done < frameCount {
            let n = min(params.maxFrames, frameCount - done)
            renderSlice(prog.pointee, channels, channelCount, offset: done, frames: n,
                        chainChannels: params.channels, plane: params.maxFrames, rampStep: params.rampStep)
            done += n
        }
    }

    private func renderSlice(_ prog: ProgramData, _ io: UnsafePointer<EQChannelPointer>, _ ioCount: Int,
                             offset: Int, frames n: Int, chainChannels ch: Int, plane: Int, rampStep: Float) {
        var cur = bufA, dst = bufB
        // Gather.
        for c in 0..<ch {
            let s = io[min(c, ioCount - 1)]
            let d = cur + c * plane
            for i in 0..<n { d[i] = s.base[(offset + i) * s.stride] }
        }
        let bytes = UInt32(n * MemoryLayout<Float>.size)
        let list = UnsafeMutableAudioBufferListPointer(abl)
        for k in 0..<prog.count {
            let r = prog.records[k]
            guard r.active, let invoke = r.invoke, let block = r.block else { continue }
            let st = r.rt
            let target: Float = r.controls.pointee.bypass ? 1 : 0
            let mixTarget = r.controls.pointee.mix
            let ramp0 = st.pointee.bypassRamp
            let mix0 = st.pointee.lastMix
            // Keep the dry delay line current.
            let ringLen = st.pointee.ringLength
            let pos = st.pointee.ringPos
            if let ring = r.ring, ringLen > 0 {
                let mask = ringLen - 1
                for c in 0..<ch {
                    let rc = ring + c * ringLen, src = cur + c * plane
                    for i in 0..<n { rc[(pos + i) & mask] = src[i] }
                }
                st.pointee.ringPos = (pos + n) & mask
            }
            if ramp0 >= 1 && target >= 1 { continue }   // fully bypassed: don't render
            // Render the unit: input = cur (via pull block), output = dst.
            pullContext.pointee.source = cur
            list.count = ch
            for c in 0..<ch {
                list[c].mNumberChannels = 1
                list[c].mData = UnsafeMutableRawPointer(dst + c * plane)
                list[c].mDataByteSize = bytes
            }
            var flags = AudioUnitRenderActionFlags()
            let status = invoke(block, &flags, timestamp, UInt32(n), 0, abl, UnsafeRawPointer(pullBlock))
            st.pointee.lastStatus = status
            if status != noErr {
                st.pointee.renderErrors &+= 1
                for c in 0..<ch { (dst + c * plane).update(from: cur + c * plane, count: n) }
            } else {
                for c in 0..<ch {
                    let d = dst + c * plane
                    if let m = list[c].mData, m != UnsafeMutableRawPointer(d) {
                        d.update(from: m.assumingMemoryBound(to: Float.self), count: n)
                    }
                }
            }
            // Wet/dry (dry delayed by the unit's latency).
            if mix0 < 1 || mixTarget < 1, let ring = r.ring, ringLen > 0 {
                let mask = ringLen - 1
                let delay = min(st.pointee.delay, ringLen - n)
                let dm = (mixTarget - mix0) / Float(n)
                for c in 0..<ch {
                    let rc = ring + c * ringLen, d = dst + c * plane
                    var m = mix0
                    for i in 0..<n {
                        m += dm
                        let dry = rc[(pos + i - delay + ringLen) & mask]
                        d[i] = dry + (d[i] - dry) * m
                    }
                }
            }
            st.pointee.lastMix = mixTarget
            // Bypass ramp towards the undelayed input.
            if ramp0 != target || ramp0 > 0 {
                var b = ramp0
                for c in 0..<ch {
                    let d = dst + c * plane, s = cur + c * plane
                    b = ramp0
                    for i in 0..<n {
                        b = target > b ? min(target, b + rampStep) : max(target, b - rampStep)
                        if b > 0 { d[i] = d[i] + (s[i] - d[i]) * b }
                    }
                }
                st.pointee.bypassRamp = b
                if b >= 1 { continue }   // ramp finished into bypass: `cur` already holds the dry signal
            }
            swap(&cur, &dst)
        }
        timestamp.pointee.mSampleTime += Double(n)
        // Scatter back.
        for c in 0..<min(ch, ioCount) {
            let d = io[c], s = cur + c * plane
            for i in 0..<n { d.base[(offset + i) * d.stride] = s[i] }
        }
    }

    // MARK: Offline

    /// Offline helper: process planar arrays in place (allocates; not for the audio thread).
    public func processOffline(_ channels: inout [[Float]]) {
        guard let frames = channels.first?.count, frames > 0 else { return }
        let n = channels.count
        let bufs = channels.map { ch -> UnsafeMutablePointer<Float> in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: frames)
            ch.withUnsafeBufferPointer { p.initialize(from: $0.baseAddress!, count: frames) }
            return p
        }
        defer { bufs.forEach { $0.deallocate() } }
        let ptrs = UnsafeMutablePointer<EQChannelPointer>.allocate(capacity: n)
        defer { ptrs.deallocate() }
        for c in 0..<n { (ptrs + c).initialize(to: EQChannelPointer(base: bufs[c], stride: 1)) }
        // Feed in callback-sized blocks like a device would.
        var done = 0
        let block = maxFrames
        while done < frames {
            let k = min(block, frames - done)
            for c in 0..<n { ptrs[c] = EQChannelPointer(base: bufs[c] + done, stride: 1) }
            process(ptrs, channelCount: n, frameCount: k)
            done += k
        }
        for c in 0..<n { channels[c] = Array(UnsafeBufferPointer(start: bufs[c], count: frames)) }
    }
}

import Foundation
import MPCore
import MPEngine
import MPProfile

/// Stream format an insert is prepared for.
public struct InsertFormat: Sendable, Equatable, Hashable, Codable {
    public var sampleRate: Double
    /// Channels passed to ``AudioInsert/process(_:channelCount:frameCount:)`` (1 = mono, 2 = stereo, …).
    public var channelCount: Int

    public init(sampleRate: Double, channelCount: Int) {
        self.sampleRate = sampleRate
        self.channelCount = channelCount
    }
}

/// A realtime processor that runs *in place* on a set of channels. This is the seam between MPEngine's
/// correction path (and the passthrough engine) and anything hosted here: a ``PluginChain`` today, a VST3
/// shim later (docs/host.md).
///
/// Contract:
/// * ``prepare(format:maxFrames:)`` and ``reset()`` run on a control thread while the stream is stopped (or
///   before it starts). They may allocate.
/// * ``process(_:channelCount:frameCount:)`` runs on the audio thread: no allocation, locks, ObjC messaging or
///   ARC traffic. `frameCount` may exceed `maxFrames` (implementations slice). `channelCount` may be lower than
///   the prepared count (missing channels are left alone) but never higher than it matters: extra channels are
///   passed through untouched.
/// * ``latencyFrames`` is the delay the insert adds at the prepared rate (for latency readouts / PDC).
public protocol AudioInsert: AnyObject {
    func prepare(format: InsertFormat, maxFrames: Int) throws
    func process(_ channels: UnsafePointer<EQChannelPointer>, channelCount: Int, frameCount: Int)
    var latencyFrames: Int { get }
    func reset()
    /// A C-callable form of ``process(_:channelCount:frameCount:)`` for audio threads (no existential dispatch, so
    /// no retain/release per call). A default implementation is provided; concrete hosts may specialise it.
    func makeRenderCallback() -> InsertRenderCallback
}

/// `process` as a plain C function pointer + context: what an audio thread stores and calls. Calling it costs one
/// indirect call; there is no Swift ARC or dynamic dispatch. ``owner`` keeps the context alive (hold the callback
/// for as long as the audio thread may call it).
///
/// This is also the exact shape proposed for MPEngine's insert hook (MPEngine cannot import MPHost; it would declare
/// an identical struct, see docs/host.md).
public struct InsertRenderCallback {
    /// (context, channels: `UnsafePointer<EQChannelPointer>` as raw, channelCount, frameCount). Raw because a Swift
    /// struct pointer is not C-representable.
    public typealias Function = @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer, Int, Int) -> Void
    public let context: UnsafeMutableRawPointer
    public let function: Function
    /// Strong reference that keeps `context` valid. Never touched on the audio thread.
    public let owner: AnyObject

    public init(context: UnsafeMutableRawPointer, function: Function, owner: AnyObject) {
        self.context = context; self.function = function; self.owner = owner
    }

    /// Audio thread.
    @inline(__always)
    public func callAsFunction(_ channels: UnsafePointer<EQChannelPointer>, channelCount: Int, frameCount: Int) {
        function(context, UnsafeRawPointer(channels), channelCount, frameCount)
    }
}

/// Boxes any insert behind a guaranteed (+0) class reference for the default ``AudioInsert/makeRenderCallback()``.
final class InsertBox {
    let insert: AudioInsert
    init(_ i: AudioInsert) { insert = i }
}

extension AudioInsert {
    public func makeRenderCallback() -> InsertRenderCallback {
        let box = InsertBox(self)
        return InsertRenderCallback(context: Unmanaged.passUnretained(box).toOpaque(), function: { ctx, ch, n, f in
            let p = ch.assumingMemoryBound(to: EQChannelPointer.self)
            Unmanaged<InsertBox>.fromOpaque(ctx)._withUnsafeGuaranteedRef { $0.insert.process(p, channelCount: n, frameCount: f) }
        }, owner: box)
    }
}

/// Where a plugin chain sits relative to MonitorPower's correction EQ in the output path.
public enum InsertPosition: String, Sendable, Codable, CaseIterable {
    /// Plugins see the uncorrected signal; the EQ corrects their output too (e.g. a creative EQ/compressor).
    case preEQ
    /// Plugins see the corrected signal (e.g. a final limiter or a room-reverb effect).
    case postEQ
}

/// Reference composition of ``EQRenderer`` with optional pre- and post-EQ inserts, operating on the same
/// buffers MPEngine's IOProc sees. It is both the offline test harness for the output-path insert and the exact
/// specification of the hook MPEngine needs (docs/host.md, "MPEngine hook"):
///
///     tap channels ──► [pre insert, in place on a scratch copy] ──► EQRenderer ──► output channels
///                                                                     └──► [post insert, in place on outputs]
///
/// Realtime-safe: the scratch buffers are allocated in `init`/``prepare(sampleRate:channels:maxFrames:)``.
public final class EQInsertComposer: @unchecked Sendable {
    public let renderer: EQRenderer
    public private(set) var preInsert: AudioInsert? { didSet { preCallback = preInsert?.makeRenderCallback() } }
    public private(set) var postInsert: AudioInsert? { didSet { postCallback = postInsert?.makeRenderCallback() } }
    private var preCallback: InsertRenderCallback?
    private var postCallback: InsertRenderCallback?
    private var scratch: UnsafeMutablePointer<Float>
    private var scratchPtrs: UnsafeMutablePointer<EQChannelPointer>
    private var maxChannels: Int
    private var maxFrames: Int

    public init(renderer: EQRenderer, pre: AudioInsert? = nil, post: AudioInsert? = nil,
                maxChannels: Int = 8, maxFrames: Int = 4096) {
        self.renderer = renderer
        self.preInsert = pre
        self.postInsert = post
        preCallback = pre?.makeRenderCallback()
        postCallback = post?.makeRenderCallback()
        self.maxChannels = maxChannels
        self.maxFrames = maxFrames
        scratch = .allocate(capacity: maxChannels * maxFrames)
        scratch.initialize(repeating: 0, count: maxChannels * maxFrames)
        scratchPtrs = .allocate(capacity: maxChannels)
        for c in 0..<maxChannels { (scratchPtrs + c).initialize(to: EQChannelPointer(base: scratch + c * maxFrames, stride: 1)) }
    }

    deinit { scratch.deallocate(); scratchPtrs.deallocate() }

    /// Total added latency: EQ (0) + inserts.
    public var latencyFrames: Int { renderer.latencyFrames + (preInsert?.latencyFrames ?? 0) + (postInsert?.latencyFrames ?? 0) }

    /// Set inserts (control thread, stream stopped).
    public func setInserts(pre: AudioInsert?, post: AudioInsert?) { preInsert = pre; postInsert = post }

    /// Prepare EQ + inserts for a stream (control thread, stream stopped).
    public func prepare(sampleRate: Double, channels: Int, maxFrames frames: Int) throws {
        try renderer.setSampleRate(sampleRate)
        if channels > maxChannels || frames > maxFrames {
            scratch.deallocate(); scratchPtrs.deallocate()
            maxChannels = max(maxChannels, channels); maxFrames = max(maxFrames, frames)
            scratch = .allocate(capacity: maxChannels * maxFrames)
            scratch.initialize(repeating: 0, count: maxChannels * maxFrames)
            scratchPtrs = .allocate(capacity: maxChannels)
            for c in 0..<maxChannels { (scratchPtrs + c).initialize(to: EQChannelPointer(base: scratch + c * maxFrames, stride: 1)) }
        }
        let f = InsertFormat(sampleRate: sampleRate, channelCount: channels)
        try preInsert?.prepare(format: f, maxFrames: frames)
        try postInsert?.prepare(format: f, maxFrames: frames)
    }

    /// One audio cycle. Same channel semantics as ``EQRenderer/process(inputs:inputCount:outputs:outputCount:frameCount:)``.
    public func process(inputs: UnsafePointer<EQChannelPointer>, inputCount: Int,
                        outputs: UnsafePointer<EQChannelPointer>, outputCount: Int, frameCount: Int) {
        var done = 0
        while done < frameCount {
            let n = min(maxFrames, frameCount - done)
            slice(inputs, inputCount, outputs, outputCount, offset: done, frames: n)
            done += n
        }
    }

    private func slice(_ inputs: UnsafePointer<EQChannelPointer>, _ inCount: Int,
                       _ outputs: UnsafePointer<EQChannelPointer>, _ outCount: Int, offset: Int, frames n: Int) {
        // Offset channel views (no allocation: reuse the scratch pointer array's tail is not possible for
        // caller pointers, so build offset views on the stack via withUnsafeTemporaryAllocation).
        withUnsafeTemporaryAllocation(of: EQChannelPointer.self, capacity: max(1, max(inCount, outCount))) { tmp in
            let tp = tmp.baseAddress!
            var src = inputs
            var srcCount = inCount
            if let pre = preCallback {
                let k = min(inCount, maxChannels)
                for c in 0..<k {
                    let s = inputs[c], d = scratch + c * maxFrames
                    for i in 0..<n { d[i] = s.base[(offset + i) * s.stride] }
                }
                pre(scratchPtrs, channelCount: k, frameCount: n)
                src = UnsafePointer(scratchPtrs); srcCount = k
                for c in 0..<outCount { tp[c] = EQChannelPointer(base: outputs[c].base + offset * outputs[c].stride, stride: outputs[c].stride) }
                renderer.process(inputs: src, inputCount: srcCount, outputs: tp, outputCount: outCount, frameCount: n)
            } else {
                for c in 0..<inCount { tp[c] = EQChannelPointer(base: inputs[c].base + offset * inputs[c].stride, stride: inputs[c].stride) }
                // Outputs need their own views; render input views first into a second temp.
                withUnsafeTemporaryAllocation(of: EQChannelPointer.self, capacity: max(1, outCount)) { ot in
                    let op = ot.baseAddress!
                    for c in 0..<outCount { op[c] = EQChannelPointer(base: outputs[c].base + offset * outputs[c].stride, stride: outputs[c].stride) }
                    renderer.process(inputs: tp, inputCount: inCount, outputs: op, outputCount: outCount, frameCount: n)
                    for c in 0..<outCount { tp[c] = op[c] }
                }
            }
            if let post = postCallback { post(tp, channelCount: outCount, frameCount: n) }
        }
    }

    /// Offline helper: planar arrays in place (not for the audio thread).
    public func process(_ channels: inout [[Float]]) {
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
        process(inputs: ptrs, inputCount: n, outputs: ptrs, outputCount: n, frameCount: frames)
        for c in 0..<n { channels[c] = Array(UnsafeBufferPointer(start: bufs[c], count: frames)) }
    }
}

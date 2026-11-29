import Foundation

/// A realtime processor the correction engine runs before or after its EQ, as a plain C callback (MPEngine cannot
/// import MPHost; MPHost's `InsertRenderCallback` maps onto this 1:1, see docs/host.md).
///
/// * ``function`` is called on the HAL IO thread with `(context, channels, channelCount, frameCount)`, where
///   `channels` is an `UnsafePointer<EQChannelPointer>` passed as raw. It processes **in place** and must be
///   realtime-safe (no allocation, locks, ObjC or ARC). `frameCount` never exceeds the `maxFrames` given to
///   ``prepare``.
/// * ``prepare`` runs on the engine's control queue with the stream stopped (or before the insert is first handed
///   to the IO thread), with the sample rate, channel count and maximum frames per call.
/// * ``owner`` keeps ``context`` alive; the engine holds it for as long as the IO thread may call the function and
///   never touches it on the IO thread.
public struct RenderInsert {
    /// `(context, channels: UnsafePointer<EQChannelPointer> as raw, channelCount, frameCount)`.
    public typealias Function = @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer, Int, Int) -> Void

    public var context: UnsafeMutableRawPointer
    public var function: Function
    /// Delay the insert adds, in frames at the prepared rate (reported in ``CorrectionEngine/LatencyEstimate``).
    public var latencyFrames: Int
    /// Keeps `context` alive; never touched on the IO thread.
    public var owner: AnyObject
    /// `(sampleRate, channels, maxFrames)`; may allocate; called with the insert not running.
    public var prepare: (_ sampleRate: Double, _ channels: Int, _ maxFrames: Int) throws -> Void
    /// Optional live latency (e.g. a plugin chain whose latency changes when slots are added or bypassed). Called
    /// off the IO thread when status is read; when nil, ``latencyFrames`` is used.
    public var latencyProvider: (() -> Int)?

    public init(context: UnsafeMutableRawPointer, function: Function, latencyFrames: Int = 0, owner: AnyObject,
                prepare: @escaping (_ sampleRate: Double, _ channels: Int, _ maxFrames: Int) throws -> Void = { _, _, _ in },
                latencyProvider: (() -> Int)? = nil) {
        self.context = context
        self.function = function
        self.latencyFrames = latencyFrames
        self.owner = owner
        self.prepare = prepare
        self.latencyProvider = latencyProvider
    }

    /// ``latencyProvider`` if set, else ``latencyFrames``.
    public var currentLatencyFrames: Int { latencyProvider?() ?? latencyFrames }

    /// Calls the function (IO thread; for tests and offline composition).
    @inline(__always)
    public func callAsFunction(_ channels: UnsafePointer<EQChannelPointer>, channelCount: Int, frameCount: Int) {
        function(context, UnsafeRawPointer(channels), channelCount, frameCount)
    }
}

// MARK: - Realtime hand-off of the insert pair

/// The two inserts as raw IO-thread data (no references).
struct InsertPairRT {
    var preFn: RenderInsert.Function?
    var preCtx: UnsafeMutableRawPointer?
    var postFn: RenderInsert.Function?
    var postCtx: UnsafeMutableRawPointer?

    static let empty = InsertPairRT(preFn: nil, preCtx: nil, postFn: nil, postCtx: nil)

    init(preFn: RenderInsert.Function?, preCtx: UnsafeMutableRawPointer?,
         postFn: RenderInsert.Function?, postCtx: UnsafeMutableRawPointer?) {
        self.preFn = preFn; self.preCtx = preCtx; self.postFn = postFn; self.postCtx = postCtx
    }

    init(pre: RenderInsert?, post: RenderInsert?) {
        self.init(preFn: pre?.function, preCtx: pre?.context, postFn: post?.function, postCtx: post?.context)
    }
}

/// Control → IO-thread mailbox for the insert pair. The IO thread only `os_unfair_lock_trylock`s (never blocks);
/// on contention it keeps the current pair for one more cycle. `adoptedGeneration` lets the control side know when
/// the IO thread can no longer be using a previous pair (so its owners can be released off the IO thread).
final class InsertMailbox: @unchecked Sendable {
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private let pending: UnsafeMutablePointer<InsertPairRT>
    private let pendingGeneration: UnsafeMutablePointer<Int>
    /// IO-thread owned.
    let active: UnsafeMutablePointer<InsertPairRT>
    /// Written by the IO thread after adopting; read racily by the control side (word store).
    let adoptedGeneration: UnsafeMutablePointer<Int>
    private var postedGeneration = 0   // control side only

    init(initial: InsertPairRT) {
        lock = .allocate(capacity: 1); lock.initialize(to: os_unfair_lock())
        pending = .allocate(capacity: 1); pending.initialize(to: initial)
        pendingGeneration = .allocate(capacity: 1); pendingGeneration.initialize(to: 0)
        active = .allocate(capacity: 1); active.initialize(to: initial)
        adoptedGeneration = .allocate(capacity: 1); adoptedGeneration.initialize(to: 0)
    }

    deinit {
        lock.deallocate(); pending.deallocate(); pendingGeneration.deallocate()
        active.deallocate(); adoptedGeneration.deallocate()
    }

    /// Control thread: post a new pair; returns its generation.
    func post(_ pair: InsertPairRT) -> Int {
        postedGeneration += 1
        let g = postedGeneration
        os_unfair_lock_lock(lock)
        pending.pointee = pair
        pendingGeneration.pointee = g
        os_unfair_lock_unlock(lock)
        return g
    }

    /// IO thread: adopt a pending pair if the lock is free.
    @inline(__always)
    func poll() {
        guard os_unfair_lock_trylock(lock) else { return }
        let g = pendingGeneration.pointee
        if g != adoptedGeneration.pointee {
            active.pointee = pending.pointee
            adoptedGeneration.pointee = g
        }
        os_unfair_lock_unlock(lock)
    }

    /// Control thread: wait (bounded) until the IO thread adopted generation `g`.
    func waitForAdoption(_ g: Int, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while adoptedGeneration.pointee < g {
            if Date() > deadline { return false }
            usleep(1_000)
        }
        return true
    }

    /// Control thread with the IO stopped: adopt immediately.
    func adoptNow() { poll() }
}

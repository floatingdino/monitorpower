import Foundation
import MPEngine
import MPProfile

extension AudioInsert {
    /// This insert as MPEngine's ``RenderInsert`` (the correction engine's pre-/post-EQ hook, docs/host.md).
    ///
    /// The engine calls `prepare` with the stream stopped (or before handing the insert to the IO thread), and reads
    /// the insert's live ``AudioInsert/latencyFrames`` for its latency estimate. The returned value keeps the insert
    /// (and its render-callback context) alive for as long as the engine holds it.
    public func makeRenderInsert() -> RenderInsert {
        let cb = makeRenderCallback()
        let owner = RenderInsertOwner(insert: self, callbackOwner: cb.owner)
        return RenderInsert(
            context: cb.context, function: cb.function, latencyFrames: latencyFrames, owner: owner,
            prepare: { [unowned owner] rate, channels, maxFrames in
                try owner.insert.prepare(format: InsertFormat(sampleRate: rate, channelCount: channels), maxFrames: maxFrames)
            },
            latencyProvider: { [unowned owner] in owner.insert.latencyFrames })
    }
}

/// Keeps an insert and its callback context alive for the engine.
final class RenderInsertOwner {
    let insert: AudioInsert
    let callbackOwner: AnyObject
    init(insert: AudioInsert, callbackOwner: AnyObject) { self.insert = insert; self.callbackOwner = callbackOwner }
}

/// The correction engine's output effects for one profile: a pre-EQ and a post-EQ ``PluginChain`` that persist in
/// `Profile.pluginChain` (roles `output.preEQ` / `output.postEQ`) and are handed to MPEngine through
/// ``RenderInsert``s.
///
/// * Edits inside a chain (add, remove, reorder, bypass, mix) are lock-free and need no engine call.
/// * ``engineInserts()`` returns nil for an empty chain, so an unused position costs nothing on the IO thread; call
///   ``install(into:)`` again after a chain changes between empty and non-empty (``needsReinstall`` tells).
/// * Moving a slot between pre and post keeps its unit and state.
public final class OutputEffects: @unchecked Sendable {
    public let pre: PluginChain
    public let post: PluginChain
    private let lock = NSLock()
    private var installedShape: (pre: Bool, post: Bool)?

    public init(pre: PluginChain = PluginChain(), post: PluginChain = PluginChain()) {
        self.pre = pre
        self.post = post
    }

    /// The chain for a position.
    public func chain(_ position: InsertPosition) -> PluginChain { position == .preEQ ? pre : post }

    /// All slots with their position, pre first.
    public var allSlots: [(position: InsertPosition, slot: PluginSlot)] {
        pre.slots.map { (.preEQ, $0) } + post.slots.map { (.postEQ, $0) }
    }

    /// Where a slot is.
    public func position(of slotID: UUID) -> InsertPosition? {
        if pre.slot(id: slotID) != nil { return .preEQ }
        if post.slot(id: slotID) != nil { return .postEQ }
        return nil
    }

    /// Moves a slot to the other side of the EQ (appended there), keeping its unit and state.
    public func move(slotID: UUID, to position: InsertPosition) throws {
        guard let from = self.position(of: slotID), from != position, let slot = chain(from).slot(id: slotID) else { return }
        chain(from).remove(id: slotID)
        try chain(position).insert(slot)
    }

    /// Inserts for MPEngine (nil for an empty chain).
    public func engineInserts() -> (pre: RenderInsert?, post: RenderInsert?) {
        (pre.slots.isEmpty ? nil : pre.makeRenderInsert(), post.slots.isEmpty ? nil : post.makeRenderInsert())
    }

    /// True when a chain changed between empty and non-empty since the last ``install(into:)``.
    public var needsReinstall: Bool {
        let shape = (pre: !pre.slots.isEmpty, post: !post.slots.isEmpty)
        return lock.withLock { installedShape.map { $0.pre != shape.pre || $0.post != shape.post } ?? true }
    }

    /// Hands the chains to a correction engine (``CorrectionEngine/setInserts(pre:post:)``).
    public func install(into engine: CorrectionEngine) {
        let ins = engineInserts()
        engine.setInserts(pre: ins.pre, post: ins.post)
        lock.withLock { installedShape = (ins.pre != nil, ins.post != nil) }
    }

    /// Writes both chains into the profile (an empty chain removes its entry).
    public func save(into profile: inout Profile) throws {
        for position in InsertPosition.allCases {
            let role = PluginChainState.Role.output(position)
            let c = chain(position)
            if c.slots.isEmpty { profile.removePluginChainState(role: role) }
            else { try profile.setPluginChainState(c.state(role: role)) }
        }
    }

    /// Rebuilds the chains from a profile (missing plugins become unavailable slots that keep their settings).
    /// Loads units, so call it off the main thread.
    public static func restore(from profile: Profile, policy: PluginLoadingPolicy = .default,
                               format: InsertFormat = InsertFormat(sampleRate: 48_000, channelCount: 2),
                               maxFrames: Int = 4096) async -> (OutputEffects, PluginChainRestoreReport) {
        var report = PluginChainRestoreReport(unavailable: [], stateErrors: [])
        var chains: [InsertPosition: PluginChain] = [:]
        for position in InsertPosition.allCases {
            if let state = try? profile.pluginChainState(role: PluginChainState.Role.output(position)) {
                let (c, r) = await PluginChain.restore(state, policy: policy, format: format, maxFrames: maxFrames)
                chains[position] = c
                report.unavailable += r.unavailable
                report.stateErrors += r.stateErrors
            }
        }
        let fx = OutputEffects(pre: chains[.preEQ] ?? PluginChain(format: format, maxFrames: maxFrames),
                               post: chains[.postEQ] ?? PluginChain(format: format, maxFrames: maxFrames))
        return (fx, report)
    }
}

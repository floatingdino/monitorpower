import Foundation
import MPAudio
import MPProfile

/// Picks the profile for an output from a ``ProfileStore`` + its ``AssignmentTable`` and keeps a
/// ``CorrectionEngine`` in sync with it.
///
/// ```swift
/// let resolver = ProfileResolver(store: store)
/// resolver.attach(to: engine)      // engine now asks the resolver before playing on any new output,
///                                  // and re-resolves whenever the store's profiles/assignments change
/// ```
///
/// Auto-switch (T13) is then just: run the engine in `.followDefault` mode with an attached resolver.
public final class ProfileResolver: @unchecked Sendable {

    /// Identity of an output as the assignment rules see it.
    public struct Output: Hashable, Sendable {
        public var uid: String?
        public var name: String?
        public var dataSource: String?
        /// The device's default (primary) stereo pair; nil = outputs 1–2 (T25).
        public var defaultPair: ChannelPair?
        /// The device's output channel count, for validating additional pairs; nil = unknown (not validated).
        public var outputChannels: Int?

        public init(uid: String?, name: String?, dataSource: String?, defaultPair: ChannelPair? = nil,
                    outputChannels: Int? = nil) {
            self.uid = uid; self.name = name; self.dataSource = dataSource
            self.defaultPair = defaultPair; self.outputChannels = outputChannels
        }

        public init(device: AudioDevice) {
            self.init(uid: device.uid, name: device.name, dataSource: device.outputDataSourceName,
                      defaultPair: device.outputChannels >= 2 ? ChannelPair(channels: device.preferredStereoChannels) : nil,
                      outputChannels: device.outputChannels)
        }

        public init(_ info: CorrectionEngine.OutputInfo) {
            self.init(uid: info.uid, name: info.name, dataSource: info.dataSource,
                      defaultPair: ChannelPair(channels: info.channels), outputChannels: info.deviceOutputChannels)
        }

        /// Default pair used for resolution.
        var effectiveDefaultPair: ChannelPair { defaultPair ?? .front }
    }

    /// Outcome for one additional stereo pair of an output (T25).
    public struct PairDecision: Equatable, Sendable {
        public var output: Output
        public var pair: ChannelPair
        /// Rendered (an enabled rule exists and the pair is valid on the device).
        public var enabled: Bool
        public var profile: Profile?
        public var bypassed: Bool
        public var reason: AssignmentTable.Resolution.Reason
        /// Pair not on the device, overlapping the default pair, or its profile couldn't be loaded (then it plays flat).
        public var problem: String?
        /// The pair itself can't be rendered on this device (not on it / overlapping the default pair).
        public var isInvalidPair: Bool
    }

    /// Outcome for one output.
    public struct Decision: Equatable, Sendable {
        public var output: Output
        /// Profile to apply (nil = flat / no correction).
        public var profile: Profile?
        /// Assignment says bypass.
        public var bypassed: Bool
        public var reason: AssignmentTable.Resolution.Reason
        /// Set when the assigned profile could not be loaded or the assignments file is unreadable; the engine
        /// then runs flat rather than guessing.
        public var problem: String?
    }

    public let store: ProfileStore
    private let lock = NSLock()
    private var engine: CorrectionEngine?
    private var storeToken: UUID?
    private var last: Decision?
    private var lastPairs: [PairDecision] = []
    private var callbacks: [UUID: @Sendable (Decision) -> Void] = [:]
    private var _renderTransform: (@Sendable (Profile) -> Profile)?

    public init(store: ProfileStore) {
        self.store = store
    }

    /// T35: maps a resolved profile to what the engine renders (the app composes tone trims onto the fitted EQ here,
    /// `Profile.applyingTrims(headroom:)`). Applied to every profile handed to an engine (main pair and additional
    /// pairs), never to ``resolve(_:)`` / ``resolvePairs(_:)``, which return the stored profile for display.
    /// nil (default) = profiles are rendered as stored. Setting it re-applies the attached engine's profile.
    public var renderTransform: (@Sendable (Profile) -> Profile)? {
        get { lock.withLock { _renderTransform } }
        set {
            let e = lock.withLock { () -> CorrectionEngine? in _renderTransform = newValue; return engine }
            e?.refreshProfile()
        }
    }

    /// `profile` as an engine renders it (``renderTransform`` applied).
    public func renderProfile(_ profile: Profile?) -> Profile? {
        guard let profile, let t = renderTransform else { return profile }
        return t(profile)
    }

    deinit { detach() }

    /// Most recent decision made for an attached engine.
    public var lastDecision: Decision? { lock.withLock { last } }

    /// Most recent additional-pair decisions made for an attached engine.
    public var lastPairDecisions: [PairDecision] { lock.withLock { lastPairs } }

    /// Resolve an output's default pair (reads the store; no side effects).
    public func resolve(_ output: Output) -> Decision {
        let (table, issue) = store.loadAssignments()
        let r = table.resolve(uid: output.uid, name: output.name, dataSource: output.dataSource, pair: nil,
                              defaultPair: output.effectiveDefaultPair)
        var problem = issue.map { "assignments: \($0.message)" }
        var profile: Profile?
        if let id = r.profileID {
            do { profile = try store.load(id: id) } catch { problem = "profile \(id) could not be loaded: \(error)" }
        }
        return Decision(output: output, profile: profile, bypassed: r.bypassed, reason: r.reason, problem: problem)
    }

    /// Resolve one channel pair of an output (nil or the default pair = ``resolve(_:)``'s answer as a pair decision).
    public func resolve(_ output: Output, pair: ChannelPair) -> PairDecision {
        resolve(output, pair: pair, table: store.loadAssignments().table)
    }

    private func resolve(_ output: Output, pair: ChannelPair, table: AssignmentTable) -> PairDecision {
        let def = output.effectiveDefaultPair
        let r = table.resolve(uid: output.uid, name: output.name, dataSource: output.dataSource, pair: pair, defaultPair: def)
        var pairProblem: String?
        if pair != def {
            if !pair.isWellFormed {
                pairProblem = "pair \(pair) is not two distinct channels"
            } else if let n = output.outputChannels, !pair.fits(outputChannels: n) {
                pairProblem = "outputs \(pair.displayName) are not on this device (\(n) outputs)"
            } else if pair.left == def.left || pair.left == def.right || pair.right == def.left || pair.right == def.right {
                pairProblem = "outputs \(pair.displayName) overlap the main pair \(def.displayName)"
            }
        }
        var problem = pairProblem
        var profile: Profile?
        if let id = r.profileID {
            do { profile = try store.load(id: id) } catch { problem = problem ?? "profile \(id) could not be loaded: \(error)" }
        }
        return PairDecision(output: output, pair: pair, enabled: r.active && pairProblem == nil,
                            profile: profile, bypassed: r.bypassed, reason: r.reason, problem: problem,
                            isInvalidPair: pairProblem != nil)
    }

    /// Every additional pair (other than the default pair) that a rule names for this output, enabled or not, with
    /// problems for pairs the device doesn't have.
    public func resolvePairs(_ output: Output) -> [PairDecision] {
        let table = store.loadAssignments().table
        return table.additionalPairs(uid: output.uid, name: output.name, dataSource: output.dataSource,
                                     defaultPair: output.effectiveDefaultPair)
            .map { resolve(output, pair: $0, table: table) }
    }

    /// The engine settings for an output's additional pairs (invalid pairs left out; they are in ``resolvePairs(_:)``).
    public func pairSettings(_ output: Output) -> [CorrectionEngine.PairSetting] {
        Self.settings(resolvePairs(output), transform: renderTransform)
    }

    /// Pairs from assignment rules play the main mix (`PairInput.mainMix`): the app's channel-pair UI promises that a
    /// switched-on pair plays "the corrected Mac audio" there (T25; kept for T49's device-stream tap, docs/engine.md).
    static func settings(_ ds: [PairDecision], transform: ((Profile) -> Profile)? = nil) -> [CorrectionEngine.PairSetting] {
        ds.filter { !$0.isInvalidPair }
            .map { CorrectionEngine.PairSetting(channels: $0.pair.channels, enabled: $0.enabled,
                                                profile: $0.profile.map { p in transform?(p) ?? p },
                                                bypassed: $0.bypassed, input: .mainMix) }
    }

    /// Called with every decision applied to the attached engine. Returns a token for ``removeDecisionHandler(_:)``.
    @discardableResult
    public func addDecisionHandler(_ h: @escaping @Sendable (Decision) -> Void) -> UUID {
        let t = UUID()
        lock.withLock { callbacks[t] = h }
        return t
    }

    public func removeDecisionHandler(_ t: UUID) {
        _ = lock.withLock { callbacks.removeValue(forKey: t) }
    }

    /// Resolve `output` and apply the result to `engine` once (no subscription). A missing profile applies flat.
    @discardableResult
    public func apply(for output: Output, to engine: CorrectionEngine) throws -> Decision {
        let d = resolve(output)
        try engine.apply(profile: renderProfile(d.profile), assignmentBypassed: d.bypassed)
        let pairs = resolvePairs(output)
        engine.setPairs(Self.settings(pairs, transform: renderTransform))
        let hs: [@Sendable (Decision) -> Void] = lock.withLock { last = d; lastPairs = pairs; return Array(callbacks.values) }
        for h in hs { h(d) }
        return d
    }

    /// Become the engine's profile provider and follow store changes.
    public func attach(to engine: CorrectionEngine) {
        detach()
        lock.withLock { self.engine = engine }
        engine.setProfileProvider { [weak self] info in
            guard let self else { return (nil, false) }
            let d = self.resolve(Output(info))
            let hs: [@Sendable (Decision) -> Void] = self.lock.withLock { self.last = d; return Array(self.callbacks.values) }
            // Runs on the engine's queue: notify asynchronously so handlers may call back into the engine.
            if !hs.isEmpty { DispatchQueue.global(qos: .utility).async { for h in hs { h(d) } } }
            return (self.renderProfile(d.profile), d.bypassed)
        }
        engine.setPairProvider { [weak self] info in
            guard let self else { return [] }
            let ds = self.resolvePairs(Output(info))
            self.lock.withLock { self.lastPairs = ds }
            return Self.settings(ds, transform: self.renderTransform)
        }
        let token = store.addObserver { [weak self] _ in
            guard let self, let e = self.lock.withLock({ self.engine }) else { return }
            e.refreshProfile()
        }
        lock.withLock { storeToken = token }
    }

    /// Stop providing profiles / observing the store.
    public func detach() {
        let (e, t) = lock.withLock { () -> (CorrectionEngine?, UUID?) in
            defer { engine = nil; storeToken = nil }
            return (engine, storeToken)
        }
        if let t { store.removeObserver(t) }
        e?.setProfileProvider(nil)
        e?.setPairProvider(nil)
    }
}

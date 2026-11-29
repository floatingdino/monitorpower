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

        public init(uid: String?, name: String?, dataSource: String?) {
            self.uid = uid; self.name = name; self.dataSource = dataSource
        }

        public init(device: AudioDevice) {
            self.init(uid: device.uid, name: device.name, dataSource: device.outputDataSourceName)
        }

        public init(_ info: CorrectionEngine.OutputInfo) {
            self.init(uid: info.uid, name: info.name, dataSource: info.dataSource)
        }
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
    private var callbacks: [UUID: @Sendable (Decision) -> Void] = [:]

    public init(store: ProfileStore) {
        self.store = store
    }

    deinit { detach() }

    /// Most recent decision made for an attached engine.
    public var lastDecision: Decision? { lock.withLock { last } }

    /// Resolve an output (reads the store; no side effects).
    public func resolve(_ output: Output) -> Decision {
        let (table, issue) = store.loadAssignments()
        let r = table.resolve(uid: output.uid, name: output.name, dataSource: output.dataSource)
        var problem = issue.map { "assignments: \($0.message)" }
        var profile: Profile?
        if let id = r.profileID {
            do { profile = try store.load(id: id) } catch { problem = "profile \(id) could not be loaded: \(error)" }
        }
        return Decision(output: output, profile: profile, bypassed: r.bypassed, reason: r.reason, problem: problem)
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
        try engine.apply(profile: d.profile, assignmentBypassed: d.bypassed)
        let hs: [@Sendable (Decision) -> Void] = lock.withLock { last = d; return Array(callbacks.values) }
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
            return (d.profile, d.bypassed)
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
    }
}

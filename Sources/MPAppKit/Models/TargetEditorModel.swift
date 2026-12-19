import Foundation
import MPCore
import MPCurves
import MPProfile
import Observation

// T48: state of the target curve editor (sheet over the Profiles editor or the Targets list). Edits a node list
// (`EditableTarget`, MPCurves) with undo/redo; saving goes through `TargetLibrary` as a named user target, and "Use for
// this profile" refits the profile's stored measurement through the T28 retarget path (no new sweep). Tone trims
// (T35) are a separate layer on the profile and are never touched here.

@MainActor
@Observable
public final class TargetEditorModel {
    /// One undoable state.
    struct Snapshot: Equatable {
        var target: EditableTarget
        var selection: Int?
    }

    /// Arrow-key step sizes.
    public enum Step: Sendable {
        case fine, normal, coarse
        /// Level step in dB: 0.1 / 0.5 / 2.
        public var levelDB: Double { switch self { case .fine: 0.1; case .normal: 0.5; case .coarse: 2 } }
        /// Frequency step in octaves: 1/48 / 1/12 / 1/3.
        public var octaves: Double { switch self { case .fine: 1.0 / 48; case .normal: 1.0 / 12; case .coarse: 1.0 / 3 } }
    }

    public let app: AppModel
    /// The user target being edited (saving overwrites it), nil for a new target.
    public private(set) var editingID: String?
    /// Where the curve came from (id, name), for "Reset to source" and the saved target's notes.
    public let sourceID: String?
    public let sourceName: String
    /// Profile the editor was opened from: its stored measurement is drawn behind the target and "Use for this
    /// profile" refits it.
    public let profileID: UUID?

    public private(set) var target: EditableTarget
    public var selection: Int? {
        didSet { if let s = selection, !target.nodes.indices.contains(s) { selection = nil } }
    }
    public var name: String
    /// Bumped on every curve change (drives the debounced prediction).
    public private(set) var revision = 0
    /// Last save / use result for the sheet's status line; clears itself after a few seconds (`NoticeTimer`).
    public private(set) var notice: String? {
        didSet { noticeTimer.shown(notice) { [weak self] in self?.notice = nil } }
    }
    @ObservationIgnored private let noticeTimer = NoticeTimer()
    public var error: UserFacingError?
    /// Fitting for "Use for this profile" is running.
    public private(set) var busy = false

    /// The profile's stored measurement (left / single channel), if it has one.
    public let measurement: FrequencyResponse?
    /// Predicted response after refitting the measurement to the current curve (nil until computed or when the
    /// profile can't be refitted). Stale while `predictionRevision != revision`.
    public private(set) var prediction: FrequencyResponse?
    public private(set) var predictionRevision = -1
    public private(set) var predictionProblem: String?

    private let source: EditableTarget
    private var undoStack: [Snapshot] = []
    private var redoStack: [Snapshot] = []
    private var dragStart: Snapshot?

    /// Opens target `targetID` (nil = flat). A user target made in the editor is edited in place; any other target
    /// (built-in, imported) is the source of a new user target.
    public init(app: AppModel, targetID: String?, profileID: UUID? = nil, newTarget: Bool = false) {
        self.app = app
        self.profileID = profileID
        let curve = targetID.flatMap { app.targets.curve(id: $0) }
        let editable = curve.map { EditableTarget(curve: $0) } ?? .flat
        if let curve, !newTarget, app.targets.isEditorTarget(id: curve.id) {
            editingID = curve.id
            name = curve.displayName
            sourceID = curve.editorData?.sourceID
            sourceName = curve.editorData?.sourceName ?? "Flat"
        } else {
            editingID = nil
            sourceID = curve?.id
            sourceName = curve?.displayName ?? "Flat"
            name = app.targets.uniqueName(curve.map { "\($0.displayName) (custom)" } ?? "Custom target")
        }
        target = editable
        source = editable
        let p = profileID.flatMap { app.profile(id: $0) }
        measurement = p.flatMap { prof in
            (try? prof.refitPlan()).flatMap { $0.basis == .filterResponse ? nil : $0.left }
        }
    }

    // MARK: Derived

    public var nodes: [TargetNode] { target.nodes }
    public var problems: [EditableTargetError] { target.problems }
    public var canSave: Bool { target.isValid && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !busy }
    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }
    public var isModified: Bool { target != source }
    public var canUseForProfile: Bool { profileID != nil && measurement != nil }
    public var selectedNode: TargetNode? { selection.map { target.nodes[$0] } }

    /// "Node 3, 105 Hz, +4.5 dB" (1-based, T40 formatting).
    public func accessibilityLabel(forNode i: Int) -> String {
        guard target.nodes.indices.contains(i) else { return "" }
        let n = target.nodes[i]
        return "Node \(i + 1), \(Fmt.hz(n.frequency)), \(Self.dbText(n.levelDB))"
    }

    static func dbText(_ v: Double) -> String { abs(v) < 0.05 ? "0.0 dB" : Fmt.db(v) }

    // MARK: Editing

    private func commit(_ change: (inout Snapshot) -> Bool) {
        var s = Snapshot(target: target, selection: selection)
        let before = s
        guard change(&s), s != before else { return }
        undoStack.append(before)
        if undoStack.count > 200 { undoStack.removeFirst() }
        redoStack.removeAll()
        apply(s)
    }

    private func apply(_ s: Snapshot) {
        let changed = s.target != target
        target = s.target
        selection = s.selection
        if changed { revision += 1; notice = nil }
    }

    static func clampLevel(_ v: Double) -> Double {
        min(max(v, EditableTarget.levelRange.lowerBound), EditableTarget.levelRange.upperBound)
    }

    /// The allowed frequency span of node `i` (between its neighbours, keeping the minimum spacing).
    func frequencyBounds(_ i: Int, in nodes: [TargetNode]) -> ClosedRange<Double> {
        let gap = pow(2, EditableTarget.minimumSpacingOctaves * 1.01)
        let lo = i > 0 ? nodes[i - 1].frequency * gap : EditableTarget.frequencyRange.lowerBound
        let hi = i < nodes.count - 1 ? nodes[i + 1].frequency / gap : EditableTarget.frequencyRange.upperBound
        return min(lo, hi)...max(lo, hi)
    }

    /// Adds a node at `frequency` (level `levelDB`, default: on the curve) and selects it. Refused (returns nil)
    /// outside 20 Hz–20 kHz or too close to an existing node.
    @discardableResult
    public func addNode(frequency: Double, levelDB: Double? = nil) -> Int? {
        guard frequency.isFinite, EditableTarget.frequencyRange.contains(frequency) else { return nil }
        if target.nodes.contains(where: { abs(log2($0.frequency / frequency)) < EditableTarget.minimumSpacingOctaves * 1.01 }) { return nil }
        let level = Self.clampLevel(levelDB ?? target.level(at: frequency))
        var index: Int?
        commit { s in
            let i = s.target.nodes.firstIndex { $0.frequency > frequency } ?? s.target.nodes.count
            s.target.nodes.insert(TargetNode(frequency: frequency, levelDB: level), at: i)
            s.selection = i
            index = i
            return true
        }
        return index
    }

    /// Deletes node `i` (default: the selection). Refused when only the minimum number of nodes is left.
    @discardableResult
    public func deleteNode(_ i: Int? = nil) -> Bool {
        guard let i = i ?? selection, target.nodes.indices.contains(i),
              target.nodes.count > EditableTarget.minimumNodeCount else { return false }
        commit { s in
            s.target.nodes.remove(at: i)
            s.selection = s.target.nodes.isEmpty ? nil : min(i, s.target.nodes.count - 1)
            return true
        }
        return true
    }

    /// Moves node `i` to (`frequency`, `levelDB`), clamped to ±20 dB and between its neighbours (so the order never
    /// changes while dragging). One undo step unless inside `beginDrag()`/`endDrag()`.
    public func moveNode(_ i: Int, frequency: Double? = nil, levelDB: Double? = nil) {
        guard target.nodes.indices.contains(i) else { return }
        let update: (inout Snapshot) -> Bool = { [self] s in
            var n = s.target.nodes[i]
            if let f = frequency, f.isFinite { n.frequency = min(max(f, frequencyBounds(i, in: s.target.nodes).lowerBound), frequencyBounds(i, in: s.target.nodes).upperBound) }
            if let l = levelDB, l.isFinite { n.levelDB = Self.clampLevel(l) }
            s.target.nodes[i] = n
            s.selection = i
            return true
        }
        if dragStart != nil {
            var s = Snapshot(target: target, selection: selection)
            _ = update(&s)
            apply(s)
        } else {
            commit(update)
        }
    }

    /// Sets node `i` from the numeric fields: the frequency may pass its neighbours (the node is re-sorted), but not
    /// onto another node's frequency. Returns false (nothing changed) when refused.
    @discardableResult
    public func setNode(_ i: Int, frequency: Double, levelDB: Double) -> Bool {
        guard target.nodes.indices.contains(i), frequency.isFinite, levelDB.isFinite else { return false }
        let f = min(max(frequency, EditableTarget.frequencyRange.lowerBound), EditableTarget.frequencyRange.upperBound)
        let others = target.nodes.enumerated().filter { $0.offset != i }.map(\.element)
        if others.contains(where: { abs(log2($0.frequency / f)) < EditableTarget.minimumSpacingOctaves * 1.01 }) { return false }
        commit { s in
            var nodes = others
            let node = TargetNode(frequency: f, levelDB: Self.clampLevel(levelDB))
            let j = nodes.firstIndex { $0.frequency > f } ?? nodes.count
            nodes.insert(node, at: j)
            s.target.nodes = nodes
            s.selection = j
            return true
        }
        return true
    }

    /// Arrow up/down: changes the selected node's level by ±`step.levelDB`.
    public func nudgeLevel(up: Bool, step: Step = .normal) {
        guard let i = selection else { return }
        moveNode(i, levelDB: target.nodes[i].levelDB + (up ? step.levelDB : -step.levelDB))
    }

    /// Moves the selected node's frequency by ±`step.octaves` (between its neighbours).
    public func nudgeFrequency(up: Bool, step: Step = .normal) {
        guard let i = selection else { return }
        moveNode(i, frequency: target.nodes[i].frequency * pow(2, up ? step.octaves : -step.octaves))
    }

    /// Selects the next / previous node (wrapping); selects the first node when none is selected.
    public func selectAdjacent(forward: Bool) {
        guard !target.nodes.isEmpty else { return }
        guard let s = selection else { selection = forward ? 0 : target.nodes.count - 1; return }
        selection = (s + (forward ? 1 : -1) + target.nodes.count) % target.nodes.count
    }

    /// Starts a drag of node `i`: the moves until `endDrag()` are one undo step.
    public func beginDrag(_ i: Int) {
        guard target.nodes.indices.contains(i) else { return }
        dragStart = Snapshot(target: target, selection: selection)
        selection = i
    }

    public func endDrag() {
        guard let start = dragStart else { return }
        dragStart = nil
        if start.target != target {
            undoStack.append(start)
            redoStack.removeAll()
        }
    }

    /// Turns the correction limit on/off or changes it. Values are clamped to 20 Hz–20 kHz.
    public func setLimit(enabled: Bool, lowHz: Double? = nil, highHz: Double? = nil) {
        commit { s in
            guard enabled else { s.target.correctionLimit = nil; return true }
            let cur = s.target.correctionLimit ?? TargetCorrectionLimit(lowHz: 20, highHz: 20_000)
            let r = EditableTarget.frequencyRange
            let lo = min(max(lowHz ?? cur.lowHz, r.lowerBound), r.upperBound)
            let hi = min(max(highHz ?? cur.highHz, r.lowerBound), r.upperBound)
            s.target.correctionLimit = TargetCorrectionLimit(lowHz: lo, highHz: hi)
            return true
        }
    }

    public func undo() {
        guard let s = undoStack.popLast() else { return }
        redoStack.append(Snapshot(target: target, selection: selection))
        apply(s)
    }

    public func redo() {
        guard let s = redoStack.popLast() else { return }
        undoStack.append(Snapshot(target: target, selection: selection))
        apply(s)
    }

    /// Back to the curve the editor opened with (undoable).
    public func resetToSource() {
        commit { s in s.target = source; s.selection = nil; return true }
    }

    /// Replaces the curve with an imported file's (undoable). See `EditableTarget.parse`.
    public func importCSV(_ text: String) throws {
        let t = try EditableTarget.parse(text)
        commit { s in s.target = t; s.selection = nil; return true }
    }

    public func importCSV(from url: URL) {
        do { try importCSV(String(contentsOf: url, encoding: .utf8)) } catch {
            self.error = UserFacingError(title: "Couldn't import the target", message: (error as? LocalizedError)?.errorDescription ?? "\(error)")
        }
    }

    public func exportCSV() -> String { target.csv(name: name) }

    // MARK: Saving

    /// Saves the curve as a user target (overwriting the one being edited, else a new one) and returns it.
    @discardableResult
    public func save() throws -> TargetCurve {
        let c = try app.saveUserTarget(target, name: name, id: editingID, sourceID: sourceID, sourceName: sourceName)
        editingID = c.id
        name = c.displayName
        notice = "Saved “\(c.displayName)”."
        return c
    }

    /// Saves, then makes it the target of the profile the editor was opened from, refitting its stored
    /// measurement (T28 path, forced refit so an earlier fit to an older version of this target is replaced).
    /// Tone trims stay as they are.
    @discardableResult
    public func saveAndUseForProfile() async -> Bool {
        guard let pid = profileID, !busy else { return false }
        busy = true
        defer { busy = false }
        do {
            let c = try save()
            let r = try await app.retargetProfile(id: pid, to: c.id, refit: true)
            notice = "Saved “\(c.displayName)” and refitted the profile from its stored measurement — no new sweep."
                + (r.warnings.isEmpty ? "" : " " + r.warnings.joined(separator: " "))
            return true
        } catch {
            self.error = UserFacingError(title: "Couldn't use the target", message: (error as? LocalizedError)?.errorDescription ?? "\(error)")
            return false
        }
    }

    // MARK: Prediction

    /// Refits the stored measurement to the current curve off the main thread and stores the predicted response
    /// (nothing is saved). The view calls it debounced after edits.
    public func updatePrediction() async {
        guard let pid = profileID, let p = app.profile(id: pid), measurement != nil else { return }
        let rev = revision
        let t = target
        guard t.isValid else { predictionProblem = "Fix the curve to see the prediction."; return }
        let result: Result<FrequencyResponse?, Error> = await Task.detached(priority: .utility) {
            Result {
                let plan = try p.refitPlan()
                let curve = try t.targetCurve(id: "preview", displayName: "preview")
                return try ProfileRetargeting.refit(plan, RetargetTarget(curve), limit: t.correctionLimit).predictedLeft
            }
        }.value
        guard rev == revision else { return }
        switch result {
        case .success(let r): prediction = r; predictionProblem = nil
        case .failure(let e): prediction = nil; predictionProblem = (e as? LocalizedError)?.errorDescription ?? "\(e)"
        }
        predictionRevision = rev
    }

    /// Measured and predicted curves shifted so their 200 Hz–2 kHz mean matches the target's (as the fitter's
    /// level normalisation does), for drawing behind the target.
    public func backgroundCurves() -> (measured: FrequencyResponse?, predicted: FrequencyResponse?) {
        guard let m = measurement else { return (nil, nil) }
        let band: ClosedRange<Double> = 200...2000
        let smooth = DisplaySmoothing.sixthOctave
        let mc = smooth.apply(to: PlotTrace.compact(m))
        let grid = FrequencyGrid.logSpaced(fmin: 200, fmax: 2000, pointsPerOctave: 12)
        let targetMean = target.levels(on: grid).reduce(0, +) / Double(grid.count)
        let off = targetMean - (mc.meanLevel(in: band) ?? 0)
        let pred = prediction.map { p -> FrequencyResponse in
            let pc = smooth.apply(to: PlotTrace.compact(p))
            return pc.offset(by: targetMean - (pc.meanLevel(in: band) ?? 0))
        }
        return (mc.offset(by: off), pred)
    }
}

import Foundation
import RTCore
import RTCurves
import RTProfile
import Observation

// T37: measurement history per output in the app — the store next to the profiles, the "History" tab's model (list
// per output, overlay any two, difference summary, delete, drift note, "use as this profile's measurement and refit").

extension AppModel {
    /// The measurement history store (`<support>/History/`), sharing the profile store's clock and trash.
    public var historyStore: MeasurementHistoryStore {
        let trash = environment.trash
        return MeasurementHistoryStore(directory: environment.paths.support, now: environment.now, trash: { try trash.trash($0) })
    }

    /// The profile the assignments give `output` (nil = none / bypassed / unknown output).
    public func assignedProfile(for output: HistoryOutput) -> Profile? {
        guard !output.isUnknown else { return nil }
        let res = assignments.resolve(uid: output.deviceUID, name: output.deviceName, dataSource: output.dataSource,
                                      pair: output.pair, defaultPair: .front)
        return profile(id: res.profileID)
    }

    /// Makes `entry` the stored measurement of profile `id` and refits it to its current target (T28 refit path, no
    /// sweep), then saves. Cached fits for other targets are dropped (they belong to the old measurement).
    @discardableResult
    public func useHistoryEntry(_ entry: MeasurementHistoryEntry, asMeasurementOf id: UUID) async throws -> RetargetReport {
        guard let start = profile(id: id) else { throw RetargetError.notRefittable("The profile no longer exists.") }
        guard let targetID = start.targetID, let curve = targets.curve(id: targetID) else {
            throw RetargetError.notRefittable("“\(start.name)” has no target in the library to refit to.")
        }
        let replaced = try start.replacingMeasurement(with: entry)
        let now = environment.now()
        let result = try await Task.detached(priority: .userInitiated) {
            try ProfileRetargeting.retarget(replaced, to: curve, refit: true, now: now)
        }.value
        try save(result.profile)
        return result.report
    }
}

/// State of the History tab.
@MainActor
@Observable
public final class MeasurementHistoryModel {
    /// One output's entries, newest first, with the drift check of its latest entry.
    public struct OutputGroup: Identifiable, Equatable {
        public var id: String { output.key }
        public var output: HistoryOutput
        public var entries: [MeasurementHistoryEntry]
        /// The profile currently assigned to the output.
        public var assignedProfile: Profile?
        /// Latest entry vs the measurement the assigned profile was fitted to (nil: nothing to compare).
        public var drift: MeasurementDrift.Report?
        public var driftNote: String? { drift?.driftNote }
    }

    @ObservationIgnored public let app: AppModel
    @ObservationIgnored private let store: MeasurementHistoryStore

    public private(set) var groups: [OutputGroup] = []
    public private(set) var issues: [String] = []
    public var selectedOutputKey: String? { didSet { if selectedOutputKey != oldValue { selection = [] } } }
    /// Selected entries in selection order: A (older pick) then B. At most two.
    public private(set) var selection: [UUID] = []
    public var error: UserFacingError?
    /// A confirmation; clears itself after a few seconds (`NoticeTimer`).
    public private(set) var notice: String? {
        didSet { noticeTimer.shown(notice) { [weak self] in self?.notice = nil } }
    }
    @ObservationIgnored private let noticeTimer = NoticeTimer()
    public private(set) var busy = false

    public init(app: AppModel, store: MeasurementHistoryStore? = nil) {
        self.app = app
        self.store = store ?? app.historyStore
        reload()
    }

    // MARK: Loading

    /// Migrates measured profiles' stored snapshots (read-only, idempotent), then reloads every entry.
    public func reload() {
        var problems: [String] = []
        do { try store.migrate(profiles: app.profiles, assignments: app.assignments) } catch {
            problems.append("Couldn't add saved profiles' measurements to the history: \(error.localizedDescription)")
        }
        let (entries, loadIssues) = store.loadAll()
        problems += loadIssues.map(\.description)
        issues = problems
        var order: [String] = []
        var byKey: [String: [MeasurementHistoryEntry]] = [:]
        for e in entries {
            if byKey[e.output.key] == nil { order.append(e.output.key) }
            byKey[e.output.key, default: []].append(e)
        }
        // Known outputs first (most recently measured first), the unassigned bucket last.
        order.sort { a, b in
            let ua = byKey[a]?.first?.output.isUnknown ?? true, ub = byKey[b]?.first?.output.isUnknown ?? true
            return ua != ub ? !ua : false
        }
        groups = order.map { key in
            let es = byKey[key] ?? []
            let out = es[0].output
            let profile = app.assignedProfile(for: out)
            let drift = es.first.flatMap { e in profile.flatMap { MeasurementDrift.check(e, against: $0) } }
            return OutputGroup(output: out, entries: es, assignedProfile: profile, drift: drift)
        }
        if selectedOutputKey == nil || !groups.contains(where: { $0.id == selectedOutputKey }) {
            selectedOutputKey = groups.first?.id
        }
        let ids = Set(groups.flatMap { $0.entries.map(\.id) })
        selection.removeAll { !ids.contains($0) }
    }

    public var selectedGroup: OutputGroup? { groups.first { $0.id == selectedOutputKey } }
    public var isEmpty: Bool { groups.isEmpty }

    public func entry(id: UUID) -> MeasurementHistoryEntry? {
        for g in groups { if let e = g.entries.first(where: { $0.id == id }) { return e } }
        return nil
    }

    // MARK: Selection

    /// Selects or deselects an entry. A third pick replaces the older of the two selected.
    public func toggleSelection(_ id: UUID) {
        if let i = selection.firstIndex(of: id) { selection.remove(at: i); return }
        selection.append(id)
        if selection.count > 2 { selection.removeFirst() }
    }

    /// Selects exactly these entries (A, B).
    public func select(_ ids: [UUID]) { selection = Array(ids.prefix(2)) }

    /// "A" / "B" for a selected entry.
    public func selectionLetter(_ id: UUID) -> String? {
        selection.firstIndex(of: id).map { $0 == 0 ? "A" : "B" }
    }

    public var selectedEntries: [MeasurementHistoryEntry] { selection.compactMap(entry(id:)) }

    // MARK: Overlay

    /// The selected entries on one plot: each entry level-aligned on its own (first curve's 200 Hz–2 kHz mean at 0 dB,
    /// so a left/right level difference inside an entry stays visible), A solid-ish and B in the next series style.
    public var overlayPlot: PlotModel? {
        let es = selectedEntries
        guard !es.isEmpty else { return nil }
        var traces: [PlotTrace] = []
        for (k, e) in es.enumerated() {
            let letter = es.count > 1 ? (k == 0 ? "A" : "B") : ""
            let base = PlotTrace.compact(e.curves.first?.response ?? FrequencyResponse(frequencies: [], magnitudeDB: []))
            let ref = DisplaySmoothing.sixthOctave.apply(to: base).meanLevel(in: MeasurementDrift.alignmentBand) ?? 0
            for c in e.curves {
                var head = letter
                if e.curves.count > 1 {
                    let ch = c.channel?.rawValue ?? "both"
                    head = head.isEmpty ? ch.capitalized : "\(head) \(ch)"
                }
                let label = head.isEmpty ? Self.shortDateText(e.date) : "\(head) · \(Self.shortDateText(e.date))"
                traces.append(PlotTrace(label: label, role: k == 0 ? .measurement : .reference,
                                        unsmoothed: PlotTrace.compact(c.response).offset(by: -ref)))
            }
        }
        let ranges = es.compactMap { $0.quality?.usableRange }
        var usable: ClosedRange<Double>?
        if ranges.count == es.count, let lo = ranges.map(\.lowerBound).max(), let hi = ranges.map(\.upperBound).min(), hi > lo { usable = lo...hi }
        return PlotModel(traces: traces, usableRange: usable)
    }

    /// B compared with A (1/3-octave, level-aligned over 200 Hz–2 kHz, 20 Hz–20 kHz ∩ both).
    public var difference: MeasurementDrift.Report? {
        let es = selectedEntries
        guard es.count == 2 else { return nil }
        let r = MeasurementDrift.compare(es[1], to: es[0])
        return r.channels.isEmpty ? nil : r
    }

    /// One line for the difference: "B vs A: max 4.2 dB at 120 Hz, …".
    public var differenceSummary: String? {
        guard let d = difference else { return selectedEntries.count == 2 ? "The two measurements don't overlap in frequency." : nil }
        return "B vs A: " + d.summary + (d.exceedsThreshold ? " — more than \(Int(MeasurementDrift.thresholdDB)) dB apart." : ".")
    }

    // MARK: Actions

    /// Moves an entry to the Trash (recoverable).
    public func delete(_ id: UUID) {
        do {
            try store.delete(id: id)
            selection.removeAll { $0 == id }
            notice = "Measurement moved to the Trash."
            reload()
        } catch {
            self.error = ErrorMapper.map(error, context: "Couldn't delete the measurement")
        }
    }

    /// Profiles `entry` can become the measurement of: the profile it produced (if it still exists) and the profile
    /// assigned to its output, when they can be refitted from a measurement with these channels.
    public func useCandidates(for entryID: UUID) -> [Profile] {
        guard let e = entry(id: entryID) else { return [] }
        var out: [Profile] = []
        for p in [app.profile(id: e.profileID), app.assignedProfile(for: e.output)].compactMap({ $0 })
        where !out.contains(where: { $0.id == p.id }) {
            if (try? p.replacingMeasurement(with: e)) != nil, p.targetID.flatMap(app.targets.curve(id:)) != nil { out.append(p) }
        }
        return out
    }

    /// "Use as this profile's measurement and refit".
    public func useAsMeasurement(_ entryID: UUID, profileID: UUID) async {
        guard let e = entry(id: entryID), !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await app.useHistoryEntry(e, asMeasurementOf: profileID)
            notice = "Refitted “\(app.profile(id: profileID)?.name ?? "profile")” from the measurement of \(Self.dateText(e.date))."
            error = nil
            reload()
        } catch {
            self.error = UserFacingError(title: "Couldn't refit from this measurement",
                                         message: (error as? LocalizedError)?.errorDescription ?? "\(error)")
        }
    }

    // MARK: Text

    /// "16 Feb 2030" (plot legends).
    static func shortDateText(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f.string(from: d)
    }

    static func dateText(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f.string(from: d)
    }

    /// "30 Nov 2026, 14:05 — 3-position average".
    public static func title(_ e: MeasurementHistoryEntry) -> String {
        dateText(e.date) + (e.label.isEmpty ? "" : " — \(e.label)")
    }

    /// "Quality warn · usable 40 Hz – 16 kHz · mic EMM-6 · 6 s × 2 · profile Desk".
    public static func details(_ e: MeasurementHistoryEntry) -> String {
        var parts: [String] = []
        if let q = e.quality?.verdict { parts.append("quality \(q)") }
        if let u = e.quality?.usableRange { parts.append("usable \(Fmt.range(u))") }
        if e.positionCount > 1 { parts.append("\(e.positionCount) positions") }
        if e.isLeftRight { parts.append("left + right") }
        if let m = e.micCalibration { parts.append("mic \(m)" + (e.micCalibrationInverted ? " (inverted)" : "")) }
        if let s = e.sweep?.summary, !s.isEmpty { parts.append(s) }
        if let p = e.profileName { parts.append("profile \(p)") }
        parts.append(e.origin.displayName.lowercased())
        return parts.joined(separator: " · ")
    }
}

import Foundation
import RTCore
import RTCurves
import RTProfile
import Observation

/// State of the "More" window: profiles (list, rename, duplicate, delete, manual PEQ editing with
/// live audition), assignments, import/export, targets, mic calibrations, settings and diagnostics.
@MainActor
@Observable
public final class ProfileManagerModel {
    @ObservationIgnored public let app: AppModel
    @ObservationIgnored private var auditionTask: Task<Void, Never>?

    public var selectedProfileID: UUID? { didSet { if selectedProfileID != oldValue { loadDraft() } } }
    /// Editable copy of the selected profile.
    public private(set) var draft: Profile?
    public private(set) var isDirty = false
    public private(set) var auditioning = false
    public var error: UserFacingError?
    /// A confirmation; clears itself after a few seconds (`NoticeTimer`).
    public private(set) var notice: String? {
        didSet { noticeTimer.shown(notice) { [weak self] in self?.notice = nil } }
    }
    @ObservationIgnored private let noticeTimer = NoticeTimer()
    public private(set) var loginItemMessage: String?

    public init(app: AppModel) {
        self.app = app
        selectedProfileID = app.activeProfile?.profile?.id ?? app.profiles.first?.id
        loadDraft()
    }

    // MARK: Profiles

    private func loadDraft() {
        endAudition()
        draft = app.profile(id: selectedProfileID)
        isDirty = false
    }

    public func rename(_ id: UUID, to name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        perform("Couldn't rename") {
            try app.store.rename(id: id, to: n)
            app.reloadStoreState()
            if id == selectedProfileID { draft?.name = n }
        }
    }

    @discardableResult
    public func duplicate(_ id: UUID) -> Profile? {
        var copy: Profile?
        perform("Couldn't duplicate") {
            copy = try app.store.duplicate(id: id)
            app.reloadStoreState()
            selectedProfileID = copy?.id
        }
        return copy
    }

    /// Moves the profile to the Trash (recoverable) and removes its assignments.
    public func delete(_ id: UUID) {
        perform("Couldn't delete") {
            try app.deleteProfile(id: id)
            if selectedProfileID == id { selectedProfileID = app.profiles.first?.id }
            notice = "Moved to the Trash."
        }
    }

    public func newEmptyProfile() {
        perform("Couldn't create a profile") {
            let p = try app.save(Profile(name: "New profile", kind: .other, source: .manual))
            selectedProfileID = p.id
        }
    }

    // MARK: PEQ editing

    public func updateDraft(_ body: (inout Profile) -> Void) {
        guard var d = draft else { return }
        body(&d)
        guard d != draft else { return }
        draft = d
        isDirty = true
        scheduleAudition()
    }

    public func setFilter(_ index: Int, _ filter: PEQFilter) {
        updateDraft { p in
            guard p.filters.indices.contains(index) else { return }
            p.filters[index] = Self.sanitized(filter)
        }
    }

    public func addFilter() {
        updateDraft { $0.filters.append(PEQFilter(kind: .peaking, frequency: 1000, gainDB: 0, q: 1)) }
    }

    public func removeFilter(_ index: Int) {
        updateDraft { p in if p.filters.indices.contains(index) { p.filters.remove(at: index) } }
    }

    public func setPreamp(_ db: Double) { updateDraft { $0.preampDB = max(-30, min(6, db)) } }

    static func sanitized(_ f: PEQFilter) -> PEQFilter {
        var f = f
        f.frequency = max(10, min(23_000, f.frequency.isFinite ? f.frequency : 1000))
        f.gainDB = max(-30, min(20, f.gainDB.isFinite ? f.gainDB : 0))
        f.q = max(0.1, min(30, f.q.isFinite ? f.q : 1))
        return f
    }

    /// Saves the draft. The editor edits the base (left) EQ; a right-channel override (separate left/right
    /// calibration, T23) is kept unchanged, and a left override is dropped so the edited base is what plays on the left.
    public func saveDraft() {
        guard var d = draft else { return }
        if let right = d.channelOverrides?.right, right != d.baseEQ {
            d.channelOverrides = ChannelOverrides(left: nil, right: right)
        } else {
            d.channelOverrides = nil
        }
        perform("Couldn't save") {
            draft = try app.save(d)
            isDirty = false
            endAudition()
        }
    }

    public func revertDraft() { loadDraft() }

    /// Max gain of the draft's cascade + preamp: positive values can clip (the engine's limiter catches it).
    /// Tone trims (T35) included.
    public var draftHeadroomDB: Double? {
        guard let d = draft else { return nil }
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 24)
        return ToneTrimming.effective(d).response(on: grid).magnitudeDB.max()
    }

    /// Raw / target / predicted (tone trims included when set) or the EQ curve.
    public var draftPlot: PlotModel? {
        guard let d = draft else { return nil }
        if !d.trims.isZero, let m = d.measurements.first {
            return .response(raw: m.raw, target: d.targetCurve?.resampled(to: m.raw.frequencies) ?? d.targetCurve,
                             predicted: ToneTrimming.predicted(raw: m.raw, profile: ToneTrimming.effective(d)))
        }
        return AppModel.plot(for: ToneTrimming.effective(d))
    }

    public var draftCorrectionPlot: PlotModel? {
        guard let d = draft else { return nil }
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 24)
        return .correctionOnly(ToneTrimming.effective(d).response(on: grid))
    }

    // MARK: Tone trims (T35)

    /// Saves `trims` to the selected profile (live: the engine crossfades to the new program) and mirrors them into
    /// the draft without marking it dirty. See `setTrim(bass:treble:)` / `resetTrims()`.
    func applyTrims(_ trims: ToneTrims) {
        guard let id = selectedProfileID, draft != nil, let saved = app.setTrims(trims, forProfile: id) else { return }
        draft?.trims = saved.trims
        scheduleAudition()
    }

    // MARK: Channel alignment (T43)

    /// Saves `alignment` to the selected profile (live: the engine crossfades) and mirrors it into the draft without
    /// marking it dirty, like the tone trims. See `setChannelLevel(_:for:)` and friends.
    func applyAlignment(_ alignment: ChannelAlignment) {
        guard let id = selectedProfileID, draft != nil, let saved = app.setAlignment(alignment, forProfile: id) else { return }
        draft?.alignment = saved.alignment
        scheduleAudition()
    }

    // MARK: Target (T28)

    /// Target being switched to (a refit can take a moment), nil when idle.
    public private(set) var retargetingTargetID: String?

    /// Target picker entries for the selected profile (from the stored copy, not the unsaved draft).
    public var targetChoices: [TargetChoice] {
        guard let p = app.profile(id: selectedProfileID) else { return [] }
        return app.targetChoices(for: p)
    }

    /// How switching works for the selected profile: what a refit uses, or why it can't refit.
    public var retargetNote: String? {
        guard let p = app.profile(id: selectedProfileID) else { return nil }
        do { return try p.refitPlan().summary } catch {
            return ((error as? LocalizedError)?.errorDescription ?? "\(error)")
                + (p.targetFits.count > 1 ? " Fits already made can still be switched." : "")
        }
    }

    /// Switches the selected profile's target without recalibrating (cached fits are instant; `refit` forces a
    /// new fit of the stored measurement). Refused while the draft has unsaved edits.
    public func retargetSelected(to targetID: String, refit: Bool = false) async {
        guard let id = selectedProfileID, retargetingTargetID == nil else { return }
        guard !isDirty else {
            error = UserFacingError(title: "Save or revert your edits first",
                                    message: "Switching the target replaces the filters; your unsaved edits would be lost.")
            return
        }
        retargetingTargetID = targetID
        defer { retargetingTargetID = nil }
        do {
            let r = try await app.retargetProfile(id: id, to: targetID, refit: refit)
            loadDraft()
            error = nil
            if !r.alreadyActive {
                notice = r.fromCache ? "Switched to \(r.targetName) (instant, fitted before)."
                    : "Refitted to \(r.targetName) from the stored measurement — no new sweep."
                    + (r.warnings.isEmpty ? "" : " Notes: " + r.warnings.prefix(2).joined(separator: "; "))
            }
        } catch {
            self.error = UserFacingError(title: "Couldn't switch the target",
                                         message: (error as? LocalizedError)?.errorDescription ?? "\(error)")
        }
    }

    // MARK: Audition

    public var canAudition: Bool { app.engineStatus.isRunning }

    public func setAudition(_ on: Bool) {
        if on {
            guard canAudition else {
                error = UserFacingError(title: "Correction is not running", message: "Live audition plays your edits through the running correction. Switch it on in the menu (it restarts by itself) and try again.")
                return
            }
            auditioning = true
            pushAudition()
        } else {
            endAudition()
        }
    }

    private func scheduleAudition() {
        guard auditioning else { return }
        auditionTask?.cancel()
        auditionTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled else { return }
            self?.pushAudition()
        }
    }

    private func pushAudition() {
        guard auditioning, let d = draft else { return }
        do { try app.environment.engine.audition(ToneTrimming.effective(d).stereoEQ, alignment: d.alignment, phase: d.activePhaseCorrection, profileID: d.id) } catch {
            self.error = ErrorMapper.map(error, context: "Audition")
        }
    }

    private func endAudition() {
        auditionTask?.cancel()
        if auditioning {
            auditioning = false
            app.environment.engine.endAudition()
        }
    }

    // MARK: Import / export

    @discardableResult
    public func importProfile(from url: URL) -> Profile? {
        var saved: Profile?
        perform("Couldn't import \(url.lastPathComponent)") {
            let imported = try ProfileIO.importProfile(from: url)
            saved = try app.save(imported.profile)
            selectedProfileID = saved?.id
            notice = imported.warnings.isEmpty ? "Imported “\(imported.profile.name)”."
                : "Imported with notes: " + imported.warnings.prefix(3).joined(separator: "; ")
        }
        return saved
    }

    public func export(_ id: UUID, as format: ExportFormat, to url: URL) {
        guard let p = app.profile(id: id) else { return }
        perform("Couldn't export") {
            let warnings = try ProfileIO.export(p, as: format, to: url, sampleRate: app.engineStatus.sampleRate > 0 ? app.engineStatus.sampleRate : 48_000)
            notice = warnings.isEmpty ? "Exported to \(url.lastPathComponent)."
                : "Exported to \(url.lastPathComponent) with notes: " + warnings.joined(separator: "; ")
        }
    }

    // MARK: Assignments

    public func setDefaultProfile(_ id: UUID?) { app.updateAssignments { $0.defaultProfileID = id } }
    public func setGlobalBypass(_ on: Bool) { app.updateAssignments { $0.globalBypass = on } }
    public func setProfile(_ id: UUID?, for match: DeviceMatch) { app.updateAssignments { $0.assign(id, to: match) } }
    public func setBypass(_ on: Bool, for match: DeviceMatch) { app.updateAssignments { $0.setBypassed(on, for: match) } }
    public func removeAssignment(_ match: DeviceMatch) { app.updateAssignments { $0.removeAssignment(for: match) } }

    /// Adds a rule for an output (no profile yet, i.e. "no correction" until one is picked).
    public func addAssignment(for output: OutputIdentity, dataSourceOnly: Bool) {
        let m = output.match(dataSourceOnly: dataSourceOnly && output.dataSource != nil)
        app.updateAssignments { t in
            if !t.assignments.contains(where: { $0.match == m }) { t.assign(nil, to: m) }
        }
    }

    // MARK: Channel pairs (T25)

    /// One stereo pair of a multi-output device in the Devices tab.
    public struct PairRow: Identifiable, Equatable, Sendable {
        public var id: ChannelPair { pair }
        public var pair: ChannelPair
        /// The device's default pair: always rendered (its toggle is fixed on); resolved like any device rule.
        public var isDefault: Bool
        public var enabled: Bool
        /// The rule's profile (kept while bypassed / disabled).
        public var profileID: UUID?
        public var bypassed: Bool
        public var reason: String
        public var problem: String?
    }

    /// The rule key for `pair` of `device` (device-wide, any data source; nil pair for the default pair).
    public static func pairMatch(_ device: DeviceSummary, _ pair: ChannelPair) -> DeviceMatch {
        DeviceMatch(deviceUID: device.uid, deviceName: device.name, pair: pair == device.defaultPair ? nil : pair)
    }

    /// Rows for every stereo pair of `device` (default pair first).
    public func pairRows(for device: DeviceSummary) -> [PairRow] {
        let t = app.assignments
        let pairs = device.stereoPairs + t.additionalPairs(uid: device.uid, name: device.name, dataSource: device.outputDataSource,
                                                            defaultPair: device.defaultPair).filter { !device.stereoPairs.contains($0) }
        return pairs.map { p in
            let isDefault = p == device.defaultPair
            let r = t.resolve(uid: device.uid, name: device.name, dataSource: device.outputDataSource,
                              pair: isDefault ? nil : p, defaultPair: device.defaultPair)
            var problem: String?
            if !p.fits(outputChannels: device.outputChannels) {
                problem = "Outputs \(p.displayName) are not on this device (\(device.outputChannels) outputs)"
            }
            let profileID = r.assignment?.profileID ?? (r.reason == .globalDefault ? r.profileID : nil)
            return PairRow(pair: p, isDefault: isDefault, enabled: isDefault || (r.active && problem == nil),
                           profileID: profileID, bypassed: r.assignment?.bypassed ?? false,
                           reason: isDefault ? AppModel.describe(r.reason) : (r.assignment == nil ? "Not used" : "Assigned to these outputs"),
                           problem: problem)
        }
    }

    /// Turns an additional pair on/off (the default pair can't be turned off).
    public func setPairEnabled(_ on: Bool, pair: ChannelPair, of device: DeviceSummary) {
        guard pair != device.defaultPair else { return }
        app.updateAssignments { $0.setEnabled(on, for: Self.pairMatch(device, pair)) }
    }

    /// Picks the profile for a pair (nil = flat). On an additional pair without a rule this also turns it on.
    public func setPairProfile(_ id: UUID?, pair: ChannelPair, of device: DeviceSummary) {
        app.updateAssignments { $0.assign(id, to: Self.pairMatch(device, pair)) }
    }

    public func setPairBypass(_ on: Bool, pair: ChannelPair, of device: DeviceSummary) {
        app.updateAssignments { $0.setBypassed(on, for: Self.pairMatch(device, pair)) }
    }

    // MARK: Targets & mic calibrations

    public func importTarget(from url: URL) {
        perform("Couldn't import the target") {
            let t = try app.targets.importTarget(from: url)
            notice = "Imported target “\(t.displayName)”."
            app.reloadStoreState()
        }
    }

    public func removeTarget(_ id: String) {
        perform("Couldn't remove the target") { try app.removeTarget(id: id) }   // T48: refused while a profile uses it
    }

    public func importMicCal(from url: URL) {
        perform("Couldn't read the calibration file") {
            let e = try app.micCals.importFile(url)
            notice = "Imported calibration “\(e.displayName)”."
            app.reloadStoreState()
        }
    }

    public func removeMicCal(_ id: String) {
        perform("Couldn't remove the calibration") {
            try app.micCals.remove(id: id, trash: app.environment.trash)
            app.settings.update { s in s.micCalibrationByInputUID = s.micCalibrationByInputUID.filter { $0.value != id } }
            app.reloadStoreState()
        }
    }

    /// Input device names that use a calibration file.
    public func inputs(using calID: String) -> [String] {
        let names = Dictionary(app.environment.devices.devices().map { ($0.uid, $0.name) }, uniquingKeysWith: { a, _ in a })
        return app.settings.settings.micCalibrationByInputUID.filter { $0.value == calID }.map { names[$0.key] ?? $0.key }.sorted()
    }

    // MARK: Settings

    public var launchAtLogin: Bool { app.settings.settings.launchAtLogin }

    public func setLaunchAtLogin(_ on: Bool) {
        do {
            let outcome = try app.environment.loginItem.setEnabled(on)
            app.settings.update { $0.launchAtLogin = on }
            switch outcome {
            case .registered: loginItemMessage = "Roomtone opens at login."
            case .unregistered: loginItemMessage = on ? "Couldn't register the login item." : "Won't open at login."
            case .requiresApproval: loginItemMessage = "Approve Roomtone in System Settings → General → Login Items."
            case .deferred(let reason): loginItemMessage = reason
            }
        } catch {
            self.error = ErrorMapper.map(error, context: "Launch at login")
        }
    }

    /// JSON diagnostics: versions, engine status, devices, permissions, counts. No profile contents,
    /// no file paths outside the app's own folder names.
    public func diagnosticsReport() -> Data {
        let s = app.engineStatus
        var d: [String: Any] = [:]
        d["app"] = ["version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev",
                    "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev",
                    "os": ProcessInfo.processInfo.operatingSystemVersionString,
                    "safeMode": app.safeMode]
        d["engine"] = ["phase": "\(s.phase)", "output": s.output?.displayName ?? "none", "sampleRate": s.sampleRate,
                       "bufferFrames": s.bufferFrames ?? -1, "addedLatencyFrames": s.addedLatencyFrames ?? -1,
                       "callbackLoad": s.callbackLoad, "limitedFrames": s.limitedFrames, "restarts": s.restarts,
                       "cycles": s.cycles, "bypassed": s.bypassed, "lastRebuildReason": s.lastRebuildReason ?? "",
                       "enabledByUser": app.engineEnabled]
        d["permissions"] = ["microphone": app.environment.permissions.microphone().rawValue,
                            "systemAudioRecording(diagnostic)": app.environment.permissions.systemAudioRecording().rawValue]
        d["devices"] = app.environment.devices.devices().map {
            ["name": $0.name, "uid": $0.uid, "transport": $0.transport, "in": $0.inputChannels, "out": $0.outputChannels,
             "rate": $0.sampleRate, "dataSource": $0.outputDataSource ?? "", "defaultOutput": $0.isDefaultOutput] as [String: Any]
        }
        d["profiles"] = ["count": app.profiles.count, "assignments": app.assignments.assignments.count,
                         "hasDefault": app.assignments.defaultProfileID != nil, "globalBypass": app.assignments.globalBypass]
        d["targets"] = ["builtIn": app.targets.builtInIDs.count, "custom": app.targets.custom.count]
        d["micCalibrations"] = app.micCals.entries.count
        d["issues"] = app.profileIssues
        d["active"] = ["output": app.currentOutput?.displayName ?? "none", "profile": app.activeProfile?.profile?.name ?? "none",
                       "reason": app.activeProfile?.reason ?? ""]
        return (try? JSONSerialization.data(withJSONObject: d, options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
    }

    public func exportDiagnostics(to url: URL) {
        perform("Couldn't write diagnostics") {
            try diagnosticsReport().write(to: url, options: .atomic)
            notice = "Diagnostics saved."
        }
    }

    // MARK: Helpers

    private func perform(_ context: String, _ body: () throws -> Void) {
        do { try body(); error = nil } catch { self.error = ErrorMapper.map(error, context: context) }
    }
}

import Foundation
import RTHost
import RTProfile
import Observation

/// One plug-in row of a chain editor (built from persisted state; no unit is needed to show or edit it).
public struct EffectRow: Identifiable, Equatable, Sendable {
    public var id: UUID
    /// Output chains: before or after the correction EQ. nil for the processed-mic input chain.
    public var position: InsertPosition?
    public var name: String
    public var manufacturer: String
    public var plugin: String
    public var bypassed: Bool
    public var mix: Float
    /// The plug-in is installed on this Mac (else: "missing plug-in — settings kept").
    public var isInstalled: Bool
    public var isApple: Bool
    public var hasSavedSettings: Bool

    /// A VST3 effect (S04) rather than an Audio Unit.
    public var isVST3: Bool { plugin.hasPrefix(PluginIdentifier.vst3Prefix) }
    /// Third-party Audio Units load out of process ("runs isolated"). VST3 effects run inside Roomtone.
    public var runsIsolated: Bool { !isApple && !isVST3 }
    /// Shown after the manufacturer in a chain row ("" for Apple's units).
    public var hostingNote: String { isVST3 ? " · VST3, runs inside Roomtone" : (runsIsolated ? " · runs isolated" : "") }
}

/// Pure edits on persisted chains (`PluginChainState` in `Profile.pluginChain`, or the mic chain in settings).
/// Nothing here loads a plug-in.
public enum ChainStateEditing {
    /// The "Add effect" menu: one group per manufacturer and format, Apple first, then by name. A manufacturer's
    /// VST3 effects are a group of their own ("… (VST3)") so each group runs one way.
    public static func catalogueGroups(_ catalogue: [PluginDescriptor]) -> [(manufacturer: String, plugins: [PluginDescriptor])] {
        let groups = Dictionary(grouping: catalogue) { $0.manufacturerName + ($0.identifier.isVST3 ? " (VST3)" : "") }
        return groups.keys.sorted { a, b in
            let aa = groups[a]?.first?.identifier.isApple ?? false, bb = groups[b]?.first?.identifier.isApple ?? false
            return aa != bb ? aa : a.localizedCaseInsensitiveCompare(b) == .orderedAscending
        }.map { ($0, groups[$0]!.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) }
    }

    /// Suffix of a group's menu section title: how its plug-ins run.
    public static func sectionNote(_ first: PluginDescriptor?) -> String {
        guard let id = first?.identifier, !id.isApple else { return "" }
        return id.isVST3 ? " — runs inside Roomtone" : " — runs isolated"
    }

    /// Suffix of the "Added …" confirmation.
    public static func addedNote(_ d: PluginDescriptor) -> String {
        if d.identifier.isApple { return "" }
        return d.identifier.isVST3 ? " (VST3: runs inside Roomtone, checked in a separate process first)" : " (runs isolated, out of process)"
    }

    public static func newSlot(for d: PluginDescriptor) -> PluginChainState.Slot {
        PluginChainState.Slot(id: UUID(), plugin: d.identifier.stringValue, name: d.name, manufacturer: d.manufacturerName,
                              version: d.version, bypassed: false, mix: 1, stateEncoding: nil, state: nil)
    }

    public static func rows(_ state: PluginChainState?, position: InsertPosition?, installed: Set<String>) -> [EffectRow] {
        (state?.slots ?? []).map { s in
            EffectRow(id: s.id, position: position, name: s.name, manufacturer: s.manufacturer, plugin: s.plugin,
                      bypassed: s.bypassed, mix: s.mix, isInstalled: installed.contains(s.plugin),
                      isApple: PluginIdentifier(string: s.plugin)?.isApple ?? false, hasSavedSettings: s.state != nil)
        }
    }

    /// Applies `body` to the slot `id` if present; returns whether it was found.
    @discardableResult
    public static func update(_ state: inout PluginChainState, slot id: UUID, _ body: (inout PluginChainState.Slot) -> Void) -> Bool {
        guard let i = state.slots.firstIndex(where: { $0.id == id }) else { return false }
        body(&state.slots[i])
        return true
    }

    /// Moves slot `id` by `offset` places within its chain (clamped).
    public static func move(_ state: inout PluginChainState, slot id: UUID, by offset: Int) {
        guard let i = state.slots.firstIndex(where: { $0.id == id }) else { return }
        let j = max(0, min(state.slots.count - 1, i + offset))
        guard i != j else { return }
        let s = state.slots.remove(at: i)
        state.slots.insert(s, at: j)
    }

    public static func setState(_ state: inout PluginChainState, slot id: UUID, data: Data?) {
        update(&state, slot: id) { $0.state = data?.base64EncodedString(); $0.stateEncoding = data == nil ? nil : PluginChainState.Slot.stateEncoding(forPlugin: $0.plugin) }
    }
}

/// The "Effects" section of the More window: the output plug-in chain of one profile (before/after the
/// correction EQ), edited as persisted state and saved with the profile. When that profile is the one playing,
/// `AppModel` hands the change to the engine (bypass/mix on the live units, anything else re-loads the chain).
@MainActor
@Observable
public final class EffectsModel {
    @ObservationIgnored public let app: AppModel

    /// The profile whose chain is shown (defaults to the active profile, else the first).
    public var profileID: UUID? { didSet { if profileID != oldValue { refresh() } } }
    public private(set) var catalogue: [PluginDescriptor] = []
    public private(set) var rows: [EffectRow] = []
    public var error: UserFacingError?
    /// A confirmation; clears itself after a few seconds (`NoticeTimer`).
    public private(set) var notice: String? {
        didSet { noticeTimer.shown(notice) { [weak self] in self?.notice = nil } }
    }
    @ObservationIgnored private let noticeTimer = NoticeTimer()

    public init(app: AppModel) {
        self.app = app
        profileID = app.activeProfile?.profile?.id ?? app.profiles.first?.id
        refresh()
    }

    /// Installed effect plug-ins (metadata only: Audio Units from the component registry, VST3 from the last scan).
    public func loadCatalogue() {
        let host = app.environment.host.effects
        catalogue = host.catalogue()
        vst3Quarantined = host.vst3Quarantined()
        vst3Skipped = host.vst3Skipped()
        refresh()
    }

    /// Catalogue grouped by manufacturer (and format), Apple first.
    public var catalogueGroups: [(manufacturer: String, plugins: [PluginDescriptor])] {
        ChainStateEditing.catalogueGroups(catalogue)
    }

    // MARK: VST3 (S04)

    /// A VST3 scan is running (in a helper process; the app stays responsive).
    public private(set) var isScanningVST3 = false
    /// VST3 bundles the last scan skipped ("Name: reason").
    public private(set) var vst3Skipped: [String] = []
    /// VST3 plug-ins switched off after a crash, until "Allow again".
    public private(set) var vst3Quarantined: [VST3QuarantineEntry] = []

    /// Looks for VST3 effects. Only ever on this explicit user action: every bundle is opened in a separate helper
    /// process, so a plug-in that crashes while being scanned is listed as skipped instead of taking Roomtone down.
    public func scanVST3() {
        guard !isScanningVST3 else { return }
        isScanningVST3 = true
        let host = app.environment.host.effects
        Task { [weak self] in
            _ = await host.scanVST3()
            guard let self else { return }
            self.isScanningVST3 = false
            self.loadCatalogue()
            let n = self.catalogue.filter { $0.identifier.isVST3 }.count
            self.notice = "Found \(n) VST3 effect\(n == 1 ? "" : "s")" + (self.vst3Skipped.isEmpty ? "." : ", skipped \(self.vst3Skipped.count).")
        }
    }

    /// Lifts a quarantine; the plug-in is checked again (in the helper) the next time it is loaded.
    public func allowVST3Again(_ entry: VST3QuarantineEntry) {
        app.environment.host.effects.allowVST3Again(entry.plugin)
        loadCatalogue()
        notice = "\(entry.name) is allowed again."
    }

    public var profile: Profile? { app.profile(id: profileID) }
    /// The shown profile is the one the engine plays right now.
    public var isActiveProfile: Bool { profileID != nil && profileID == app.activeProfile?.profile?.id }
    public func rows(_ position: InsertPosition) -> [EffectRow] { rows.filter { $0.position == position } }
    public var problems: [String] { isActiveProfile ? app.effectsProblems : [] }

    public func refresh() {
        let installed = Set(catalogue.map(\.identifier.stringValue))
        guard let p = profile else { rows = []; return }
        rows = InsertPosition.allCases.flatMap { pos in
            ChainStateEditing.rows(try? p.pluginChainState(role: PluginChainState.Role.output(pos)), position: pos, installed: installed)
        }
    }

    // MARK: Edits (each saves the profile)

    public func add(_ d: PluginDescriptor, position: InsertPosition = .postEQ) {
        edit("Couldn't add \(d.name)", position: position) { $0.slots.append(ChainStateEditing.newSlot(for: d)) }
        notice = "Added \(d.name)\(ChainStateEditing.addedNote(d))."
    }

    public func remove(_ id: UUID) {
        guard let pos = position(of: id) else { return }
        edit("Couldn't remove the effect", position: pos) { $0.slots.removeAll { $0.id == id } }
    }

    public func move(_ id: UUID, by offset: Int) {
        guard let pos = position(of: id) else { return }
        edit("Couldn't reorder", position: pos) { ChainStateEditing.move(&$0, slot: id, by: offset) }
    }

    public func setBypass(_ id: UUID, _ on: Bool) {
        guard let pos = position(of: id) else { return }
        edit("Couldn't change bypass", position: pos) { ChainStateEditing.update(&$0, slot: id) { $0.bypassed = on } }
    }

    public func setMix(_ id: UUID, _ mix: Float) {
        guard let pos = position(of: id) else { return }
        let m = max(0, min(1, mix))
        edit("Couldn't change the mix", position: pos) { ChainStateEditing.update(&$0, slot: id) { $0.mix = m } }
    }

    /// Moves an effect before/after the correction EQ (appended there; settings kept).
    public func setPosition(_ id: UUID, _ position: InsertPosition) {
        guard let from = self.position(of: id), from != position, var p = profile else { return }
        do {
            var src = try p.pluginChainState(role: PluginChainState.Role.output(from)) ?? PluginChainState(role: PluginChainState.Role.output(from))
            var dst = try p.pluginChainState(role: PluginChainState.Role.output(position)) ?? PluginChainState(role: PluginChainState.Role.output(position))
            guard let i = src.slots.firstIndex(where: { $0.id == id }) else { return }
            dst.slots.append(src.slots.remove(at: i))
            try Self.store(src, in: &p)
            try Self.store(dst, in: &p)
            try app.save(p)
            refresh()
            error = nil
        } catch {
            self.error = ErrorMapper.map(error, context: "Couldn't move the effect")
        }
    }

    /// Stores a unit's settings (from the editor window) in the profile.
    public func saveSettings(_ id: UUID, data: Data?) {
        guard let pos = position(of: id) else { return }
        edit("Couldn't save the plug-in settings", position: pos) { ChainStateEditing.setState(&$0, slot: id, data: data) }
    }

    public func position(of id: UUID) -> InsertPosition? { rows.first { $0.id == id }?.position }

    /// The saved slot (for the editor).
    public func savedSlot(_ id: UUID) -> PluginChainState.Slot? {
        guard let p = profile, let pos = position(of: id) else { return nil }
        return (try? p.pluginChainState(role: PluginChainState.Role.output(pos)))?.slots.first { $0.id == id }
    }

    /// Loads (or finds the running) unit for the editor window. Explicit user action.
    public func unitForEditing(_ id: UUID) async -> PluginSlot? {
        if isActiveProfile, let live = app.environment.host.effects.liveSlot(id: id) { return live }
        guard let s = savedSlot(id) else { return nil }
        do { return try await app.environment.host.effects.loadForEditing(s) }
        catch { self.error = ErrorMapper.map(error, context: "Couldn't open \(s.name)"); return nil }
    }

    static func store(_ state: PluginChainState, in p: inout Profile) throws {
        if state.slots.isEmpty { p.removePluginChainState(role: state.role) } else { try p.setPluginChainState(state) }
    }

    private func edit(_ context: String, position: InsertPosition, _ body: (inout PluginChainState) -> Void) {
        guard var p = profile else { return }
        let role = PluginChainState.Role.output(position)
        do {
            var st = try p.pluginChainState(role: role) ?? PluginChainState(role: role, channelCount: 2)
            body(&st)
            try Self.store(st, in: &p)
            try app.save(p)
            refresh()
            error = nil
        } catch {
            self.error = ErrorMapper.map(error, context: context)
        }
    }
}

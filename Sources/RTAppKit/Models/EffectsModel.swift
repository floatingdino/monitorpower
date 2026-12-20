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

    /// Third-party units load out of process ("runs isolated").
    public var runsIsolated: Bool { !isApple }
}

/// Pure edits on persisted chains (`PluginChainState` in `Profile.pluginChain`, or the mic chain in settings).
/// Nothing here loads a plug-in.
public enum ChainStateEditing {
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
        update(&state, slot: id) { $0.state = data?.base64EncodedString(); $0.stateEncoding = data == nil ? nil : "plist-binary-base64" }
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

    /// Installed effect plug-ins (metadata only).
    public func loadCatalogue() {
        catalogue = app.environment.host.effects.catalogue()
        refresh()
    }

    /// Catalogue grouped by manufacturer, Apple first.
    public var catalogueGroups: [(manufacturer: String, plugins: [PluginDescriptor])] {
        let groups = Dictionary(grouping: catalogue, by: \.manufacturerName)
        return groups.keys.sorted { a, b in
            let aa = groups[a]?.first?.identifier.isApple ?? false, bb = groups[b]?.first?.identifier.isApple ?? false
            return aa != bb ? aa : a.localizedCaseInsensitiveCompare(b) == .orderedAscending
        }.map { ($0, groups[$0]!.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) }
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
        notice = d.identifier.isApple ? "Added \(d.name)." : "Added \(d.name) (runs isolated, out of process)."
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

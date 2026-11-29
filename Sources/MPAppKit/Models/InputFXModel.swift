import Foundation
import MPAudio
import MPHost
import MPProfile
import Observation

extension AppPaths {
    /// Per-input-device strip configurations (T27), next to the profile store but in its own file.
    public var inputStripsFile: URL { support.appendingPathComponent(InputStripStore.fileName) }
}

/// "Input effects" (More → Monitoring): per input device, its channels grouped into mono/stereo strips, each with its
/// own plug-in chain, trim, mute, pan/balance, meters and routes (monitor output pair, sidetone, processed mic).
/// Persisted in `input-strips.json` (MPHost `InputStripStore`), separate from output-correction profiles.
///
/// Safety (stricter than MPHost's policy, like ``SidetoneModel``): a route to a **physical** output is only handed
/// to the engine after the user confirmed that output (device + data source) as headphones; loudspeakers are
/// refused outright. Confirmations are shared with the sidetone. Input effects never start by themselves (not at
/// launch, never in safe mode).
@MainActor
@Observable
public final class InputFXModel {
    public struct ConfirmationRequest: Equatable, Sendable {
        public var traits: OutputDeviceTraits
        public var reason: String
        public var outputName: String { traits.dataSourceName.map { "\(traits.name) — \($0)" } ?? traits.name }
    }

    @ObservationIgnored public let app: AppModel
    @ObservationIgnored public let store: InputStripStore
    @ObservationIgnored private var applyTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var startAfterConfirmation = false

    public private(set) var document: InputStripsDocument
    /// The input device being edited.
    public private(set) var deviceUID: String?
    public private(set) var runningDevices: Set<String> = []
    /// Destinations that could not run, grouping problems, refused outputs.
    public private(set) var issues: [String] = []
    public private(set) var confirmation: ConfirmationRequest?
    public private(set) var catalogue: [PluginDescriptor] = []
    public private(set) var notice: String?
    public private(set) var loadProblem: String?
    public var error: UserFacingError?

    public init(app: AppModel) {
        self.app = app
        store = InputStripStore(url: app.environment.paths.inputStripsFile)
        do { document = try store.load() } catch {
            document = InputStripsDocument()
            loadProblem = "Input effects file unreadable (\(error.localizedDescription)); starting empty. It is replaced on the next change."
        }
        let ins = Self.inputDevices(app)
        deviceUID = document.devices.first { d in ins.contains { $0.uid == d.deviceUID } }?.deviceUID
            ?? ins.first(where: \.isDefaultInput)?.uid ?? ins.first?.uid
    }

    // MARK: Devices

    static func inputDevices(_ app: AppModel) -> [DeviceSummary] {
        app.environment.devices.devices().filter { $0.inputChannels > 0 && !MonitorPowerVirtualDevice.isVirtualDeviceUID($0.uid) }
    }

    /// Input devices to choose from (MonitorPower's own devices excluded).
    public var inputs: [DeviceSummary] { Self.inputDevices(app) }
    /// Output devices for monitor/sidetone routes.
    public var outputs: [DeviceSummary] {
        app.environment.devices.devices().filter { $0.outputChannels > 0 && !MonitorPowerVirtualDevice.isVirtualDeviceUID($0.uid) }
    }
    public var device: DeviceSummary? { inputs.first { $0.uid == deviceUID } }
    public var config: InputDeviceStrips? { deviceUID.flatMap { document[deviceUID: $0] } }
    public var strips: [InputStrip] { config?.strips ?? [] }
    /// Live channel count (the saved one while the device is absent).
    public var channelCount: Int { device?.inputChannels ?? config?.channelCount ?? 0 }
    public var isRunning: Bool { deviceUID.map { runningDevices.contains($0) } ?? false }
    public var isProcessedMicAvailable: Bool { app.processedMic.isAvailable }
    public var groupingProblems: [String] { InputStripGrouping.validate(strips, channelCount: channelCount).map(\.description) }
    public var unusedChannels: [Int] { InputStripGrouping.unusedChannels(strips, channelCount: channelCount) }

    public func selectDevice(_ uid: String?) {
        guard uid != deviceUID else { return }
        deviceUID = uid
        issues = []
        confirmation = nil
    }

    // MARK: Grouping

    public func applyPreset(_ preset: InputStripGrouping.Preset) {
        edit { $0.strips = InputStripGrouping.apply(preset, to: $0.strips, channelCount: channelCount) }
        notice = preset == .allMono ? "One mono strip per input." : "Inputs grouped as stereo pairs."
    }

    public func addStrip(stereo: Bool) {
        guard let layout = InputStripGrouping.nextFreeLayout(stereo: stereo, in: strips, channelCount: channelCount) else {
            error = UserFacingError(title: "Input effects", message: stereo ? "There are no two free inputs left for a stereo strip." : "Every input is already in a strip.", recovery: nil)
            return
        }
        let routes = strips.first(where: { !$0.routes.isEmpty })?.routes.map { InputStripRoute(destination: $0.destination, levelDB: $0.levelDB, enabled: $0.enabled) } ?? []
        edit { $0.strips.append(InputStrip(layout: layout, routes: routes)) }
    }

    public func removeStrip(_ id: UUID) { edit { $0.strips.removeAll { $0.id == id } } }

    /// Layouts a strip may switch to: its own, every free input as mono, and stereo pairs of free (or its own) inputs.
    public func layoutChoices(for id: UUID) -> [InputStripLayout] {
        guard let s = strips.first(where: { $0.id == id }) else { return [] }
        let free = Set(unusedChannels).union(s.layout.channels)
        let sorted = free.sorted()
        var out: [InputStripLayout] = sorted.map { .mono(channel: $0) }
        out += sorted.filter { free.contains($0 + 1) }.map { .stereo(left: $0, right: $0 + 1) }
        if !out.contains(s.layout) { out.insert(s.layout, at: 0) }
        return out
    }

    public func setLayout(_ id: UUID, _ layout: InputStripLayout) {
        editStrip(id) { s in
            let renamed = s.name == s.layout.displayName
            s.layout = layout
            if renamed { s.name = layout.displayName }
        }
    }

    public func rename(_ id: UUID, _ name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        editStrip(id) { $0.name = n.isEmpty ? $0.layout.displayName : n }
    }

    // MARK: Strip controls

    public func setGain(_ id: UUID, _ db: Double) { editStrip(id) { $0.gainDB = max(-60, min(24, db)) } }
    public func setMuted(_ id: UUID, _ on: Bool) { editStrip(id) { $0.muted = on } }
    public func setPan(_ id: UUID, _ p: Double) { editStrip(id) { $0.pan = max(-1, min(1, p)) } }
    public func setFXBypassed(_ id: UUID, _ on: Bool) { editStrip(id) { $0.fxBypassed = on } }

    // MARK: Chains (persisted state; nothing is loaded to edit the list)

    public func loadCatalogue() { catalogue = app.environment.host.effects.catalogue() }

    public var catalogueGroups: [(manufacturer: String, plugins: [PluginDescriptor])] {
        let groups = Dictionary(grouping: catalogue, by: \.manufacturerName)
        return groups.keys.sorted { a, b in
            let aa = groups[a]?.first?.identifier.isApple ?? false, bb = groups[b]?.first?.identifier.isApple ?? false
            return aa != bb ? aa : a.localizedCaseInsensitiveCompare(b) == .orderedAscending
        }.map { ($0, groups[$0]!.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) }
    }

    public func effectRows(_ stripID: UUID) -> [EffectRow] {
        ChainStateEditing.rows(strips.first { $0.id == stripID }?.chain, position: nil,
                               installed: Set(catalogue.map(\.identifier.stringValue)))
    }

    public func addEffect(_ d: PluginDescriptor, to stripID: UUID) {
        editChain(stripID) { $0.slots.append(ChainStateEditing.newSlot(for: d)) }
        notice = d.identifier.isApple ? "Added \(d.name)." : "Added \(d.name) (runs isolated, out of process)."
    }
    public func removeEffect(_ slotID: UUID, from stripID: UUID) { editChain(stripID) { $0.slots.removeAll { $0.id == slotID } } }
    public func moveEffect(_ slotID: UUID, in stripID: UUID, by offset: Int) { editChain(stripID) { ChainStateEditing.move(&$0, slot: slotID, by: offset) } }
    public func setEffectBypass(_ slotID: UUID, in stripID: UUID, _ on: Bool) {
        editChain(stripID) { ChainStateEditing.update(&$0, slot: slotID) { $0.bypassed = on } }
    }
    public func setEffectMix(_ slotID: UUID, in stripID: UUID, _ mix: Float) {
        editChain(stripID) { ChainStateEditing.update(&$0, slot: slotID) { $0.mix = max(0, min(1, mix)) } }
    }
    /// Stores a unit's settings from the editor window.
    public func saveEffectSettings(_ slotID: UUID, in stripID: UUID, data: Data?) {
        editChain(stripID) { ChainStateEditing.setState(&$0, slot: slotID, data: data) }
    }

    /// The running unit (when this device runs) or a unit loaded with the saved settings. Explicit user action.
    public func unitForEditing(stripID: UUID, slotID: UUID) async -> PluginSlot? {
        guard let uid = deviceUID else { return nil }
        if isRunning, let live = app.environment.host.inputFX.liveSlot(deviceUID: uid, stripID: stripID, slotID: slotID) { return live }
        guard let s = strips.first(where: { $0.id == stripID })?.chain?.slots.first(where: { $0.id == slotID }) else { return nil }
        do { return try await app.environment.host.inputFX.loadForEditing(s) }
        catch { self.error = ErrorMapper.map(error, context: "Couldn't open \(s.name)"); return nil }
    }

    // MARK: Routes

    /// Output channel choices for a device: its stereo pairs, then each single channel.
    public func channelChoices(forOutput uid: String) -> [[Int]] {
        let n = outputs.first { $0.uid == uid }?.outputChannels ?? 2
        return stride(from: 0, to: n - 1, by: 2).map { [$0, $0 + 1] } + (0..<n).map { [$0] }
    }

    public static func channelLabel(_ c: [Int]) -> String {
        c.count == 2 ? "Out \(c[0] + 1)–\(c[1] + 1)" : "Out \((c.first ?? 0) + 1)"
    }

    public func addRoute(_ kind: InputStripDestination.Kind, to stripID: UUID) {
        let dest: InputStripDestination
        switch kind {
        case .processedMic:
            dest = .processedMic
        case .monitor, .sidetone:
            let out = outputs.first { $0.uid == deviceUID } ?? outputs.first
            guard let out else {
                error = UserFacingError(title: "Input effects", message: "There is no output device to route to.", recovery: nil)
                return
            }
            let ch = out.outputChannels >= 2 ? [0, 1] : [0]
            dest = kind == .monitor ? .monitor(deviceUID: out.uid, channels: ch) : .sidetone(deviceUID: out.uid, channels: ch)
        }
        editStrip(stripID) { s in
            if dest == .processedMic, s.routes.contains(where: { $0.destination == .processedMic }) { return }
            s.routes.append(InputStripRoute(destination: dest))
        }
    }

    public func removeRoute(_ routeID: UUID, from stripID: UUID) { editStrip(stripID) { $0.routes.removeAll { $0.id == routeID } } }

    public func setRouteDevice(_ routeID: UUID, in stripID: UUID, _ uid: String) {
        let n = outputs.first { $0.uid == uid }?.outputChannels ?? 0
        editRoute(routeID, in: stripID) { r in
            let ch = r.destination.channels.allSatisfy { $0 < n } ? r.destination.channels : (n >= 2 ? [0, 1] : [0])
            switch r.destination {
            case .monitor: r.destination = .monitor(deviceUID: uid, channels: ch)
            case .sidetone: r.destination = .sidetone(deviceUID: uid, channels: ch)
            case .processedMic: break
            }
        }
    }

    public func setRouteChannels(_ routeID: UUID, in stripID: UUID, _ ch: [Int]) {
        editRoute(routeID, in: stripID) { r in
            switch r.destination {
            case let .monitor(u, _): r.destination = .monitor(deviceUID: u, channels: ch)
            case let .sidetone(u, _): r.destination = .sidetone(deviceUID: u, channels: ch)
            case .processedMic: break
            }
        }
    }

    public func setRouteLevel(_ routeID: UUID, in stripID: UUID, _ db: Double) { editRoute(routeID, in: stripID) { $0.levelDB = max(-60, min(12, db)) } }
    public func setRouteEnabled(_ routeID: UUID, in stripID: UUID, _ on: Bool) { editRoute(routeID, in: stripID) { $0.enabled = on } }

    public func outputName(_ uid: String) -> String {
        uid == MonitorPowerVirtualDevice.micFeedUID ? "MonitorPower Mic" : (outputs.first { $0.uid == uid }?.name ?? uid)
    }

    // MARK: Run

    public func setEnabled(_ on: Bool) { if on { start() } else { stop() } }

    /// Starts this device's strips, or asks for a headphone confirmation first.
    public func start() {
        error = nil
        if app.safeMode { error = ErrorMapper.map(WizardRefusal.safeMode); return }
        guard let cfg = config, !cfg.strips.isEmpty else {
            error = UserFacingError(title: "Input effects", message: "Add an input strip first.", recovery: nil)
            return
        }
        let problems = groupingProblems
        guard problems.isEmpty else {
            error = UserFacingError(title: "Input effects", message: problems.joined(separator: "\n"), recovery: nil)
            return
        }
        guard cfg.strips.contains(where: { $0.routes.contains(where: \.enabled) }) else {
            error = UserFacingError(title: "Input effects", message: "Give at least one strip a route (monitor, sidetone or processed microphone).", recovery: nil)
            return
        }
        let (_, unconfirmed, _) = effective(cfg)
        if let t = unconfirmed {
            startAfterConfirmation = true
            confirmation = ConfirmationRequest(traits: t, reason: policy.evaluate(t).isAllowed
                ? "\(t.name) looks like headphones. Confirm before your inputs are played to it."
                : policy.evaluate(t).reason)
            return
        }
        edit { $0.enabled = true }
        push(force: true)
    }

    public func stop() {
        guard let uid = deviceUID else { return }
        generation += 1
        startAfterConfirmation = false
        confirmation = nil
        app.environment.host.inputFX.stop(deviceUID: uid)
        runningDevices.remove(uid)
        issues = []
        edit { $0.enabled = false }
    }

    /// "I'm using headphones on this output": remembered (shared with the sidetone), then continue.
    public func confirmHeadphones() {
        guard let c = confirmation else { return }
        app.settings.update { s in
            let conf = LoudspeakerPolicy.Confirmation(c.traits)
            if !s.sidetoneConfirmations.contains(conf) { s.sidetoneConfirmations.append(conf) }
        }
        confirmation = nil
        if startAfterConfirmation { startAfterConfirmation = false; start() } else if isRunning { push() }
    }

    public func cancelConfirmation() { confirmation = nil; startAfterConfirmation = false }

    /// Quit: stop every device.
    public func shutdown() {
        generation += 1
        app.environment.host.inputFX.stopAll()
        runningDevices = []
    }

    /// Waits for pending engine updates (tests).
    public func settled() async { await applyTask?.value }

    var policy: LoudspeakerPolicy { LoudspeakerPolicy(confirmedHeadphones: Set(app.settings.settings.sidetoneConfirmations)) }

    /// The configuration handed to the engine: routes to physical outputs that are refused or not yet confirmed are
    /// left out (the first unconfirmed output is returned for the prompt).
    func effective(_ cfg: InputDeviceStrips) -> (InputDeviceStrips, unconfirmed: OutputDeviceTraits?, refused: [String]) {
        let host = app.environment.host.inputFX
        let confirmed = Set(app.settings.settings.sidetoneConfirmations)
        var out = cfg
        var unconfirmed: OutputDeviceTraits?
        var refused: [String] = []
        for i in out.strips.indices {
            out.strips[i].routes = out.strips[i].routes.filter { r in
                guard r.enabled, r.destination.kind != .processedMic, let t = host.traits(outputUID: r.destination.deviceUID),
                      !t.isVirtual else { return true }
                if case let .refused(why) = policy.evaluate(t) {
                    if !refused.contains(why) { refused.append(why) }
                    return false
                }
                if !confirmed.contains(LoudspeakerPolicy.Confirmation(t)) {
                    if unconfirmed == nil { unconfirmed = t }
                    return false
                }
                return true
            }
        }
        return (out, unconfirmed, refused)
    }

    private func push(force: Bool = false) {
        guard let uid = deviceUID, let cfg = config, force || runningDevices.contains(uid) else { return }
        let problems = InputStripGrouping.validate(cfg.strips, channelCount: channelCount)
        guard problems.isEmpty else {
            issues = problems.map(\.description) + ["The last valid setup keeps running until this is fixed."]
            return
        }
        let (eff, unconfirmed, refused) = effective(cfg)
        if let t = unconfirmed, confirmation == nil {
            confirmation = ConfirmationRequest(traits: t, reason: policy.evaluate(t).reason)
        }
        let refusedText = refused.map { "Refused: \($0). Input effects only play to headphones." }
        let host = app.environment.host.inputFX
        let options = InputFXSession.Options(allowPhysicalOutput: true, policy: policy)
        generation += 1
        let g = generation
        let previous = applyTask
        applyTask = Task { [weak self] in
            await previous?.value
            guard let self, g == self.generation else { return }
            let result = await host.apply(eff, options: options)
            guard g == self.generation else { return }
            self.issues = refusedText + result.map { Self.describe($0, name: self.outputName($0.deviceUID)) }
            if host.isRunning(deviceUID: uid) { self.runningDevices.insert(uid) } else { self.runningDevices.remove(uid) }
        }
    }

    static func describe(_ i: InputFXSession.Issue, name: String) -> String {
        switch i.kind {
        case .needsConfirmation: return "\(name): confirm headphones first (\(i.message))"
        case .refused: return "\(name) refused: \(i.message)"
        case .missingDevice: return i.message
        case .failed: return "\(name): \(i.message)"
        }
    }

    // MARK: Readouts

    public func meters(_ stripID: UUID) -> [StripMeterReading]? {
        guard let uid = deviceUID, isRunning else { return nil }
        return app.environment.host.inputFX.meters(deviceUID: uid, stripID: stripID)
    }

    /// "6.0 ms → Headphones · 5.3 ms → MonitorPower Mic" (chain + IO + device latencies), nil while stopped.
    public func latencyText(_ stripID: UUID) -> String? {
        guard let uid = deviceUID, isRunning else { return nil }
        let l = app.environment.host.inputFX.latency(deviceUID: uid, stripID: stripID)
        guard !l.isEmpty else { return nil }
        return l.map { String(format: "%.1f ms → %@", $0.totalMilliseconds, outputName($0.deviceUID)) }.joined(separator: " · ")
    }

    // MARK: Editing plumbing

    private func edit(_ body: (inout InputDeviceStrips) -> Void) {
        guard let uid = deviceUID else { return }
        var cfg = document[deviceUID: uid]
            ?? InputDeviceStrips(deviceUID: uid, deviceName: device?.name ?? uid, channelCount: channelCount)
        let before = cfg
        body(&cfg)
        if let d = device { cfg.deviceName = d.name; cfg.channelCount = d.inputChannels }
        guard cfg != before || document[deviceUID: uid] == nil else { return }
        document[deviceUID: uid] = cfg
        do { try store.save(document); loadProblem = nil } catch {
            self.error = ErrorMapper.map(error, context: "Couldn't save the input effects")
        }
        push()
    }

    private func editStrip(_ id: UUID, _ body: (inout InputStrip) -> Void) {
        edit { cfg in
            guard let i = cfg.strips.firstIndex(where: { $0.id == id }) else { return }
            body(&cfg.strips[i])
        }
    }

    private func editRoute(_ routeID: UUID, in stripID: UUID, _ body: (inout InputStripRoute) -> Void) {
        editStrip(stripID) { s in
            guard let i = s.routes.firstIndex(where: { $0.id == routeID }) else { return }
            body(&s.routes[i])
        }
    }

    private func editChain(_ stripID: UUID, _ body: (inout PluginChainState) -> Void) {
        editStrip(stripID) { s in
            var st = s.chain ?? PluginChainState(role: s.chainRole, channelCount: s.layout.width)
            body(&st)
            st.channelCount = s.layout.width
            s.chain = st.slots.isEmpty ? nil : st
        }
    }
}

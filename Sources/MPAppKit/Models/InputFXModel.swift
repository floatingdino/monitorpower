import Foundation
import MPAudio
import MPHost
import MPProfile
import Observation

extension AppPaths {
    /// Per-input-device strip configurations (T27), next to the profile store but in its own file.
    public var inputStripsFile: URL { support.appendingPathComponent(InputStripStore.fileName) }
}

/// The one input section (T27, merged with the old "Processed microphone" in T55): pick an input device, group its
/// inputs into mono channels or stereo pairs ("strips" in the code, "inputs" in the UI), and give each its own
/// plug-ins, level and destinations — **Other apps** ("MonitorPower Mic", needs the driver) and/or **My headphones**.
/// One On/Off for the device, with a status line, input/output meters and a "no signal" hint.
/// Persisted in `input-strips.json` (MPHost `InputStripStore`), separate from output-correction profiles.
///
/// Safety (stricter than MPHost's policy, like ``SidetoneModel``): a route to a **physical** output is only handed
/// to the engine after the user confirmed that output (device + data source) as headphones; loudspeakers are
/// refused outright. Confirmations are shared with the sidetone. Input effects never start by themselves (not at
/// launch, never in safe mode).
///
/// The old standalone processed-microphone route (`AppSettings.processedMic`, a `PassthroughEngine` into Mic Feed)
/// is migrated once into a strip with an "Other apps" route (``migrateLegacyProcessedMic()``); its settings stay in
/// the settings file as a backup.
@MainActor
@Observable
public final class InputFXModel {
    public struct ConfirmationRequest: Equatable, Sendable {
        public var traits: OutputDeviceTraits
        public var reason: String
        public var outputName: String { traits.dataSourceName.map { "\(traits.name) — \($0)" } ?? traits.name }
    }

    /// Where an input can go, in the UI's words.
    public enum Destination: String, Sendable, CaseIterable {
        /// "Other apps (MonitorPower Mic)": the driver's hidden Mic Feed.
        case otherApps
        /// "My headphones": a monitor/sidetone route to a (confirmed) headphone output.
        case headphones
    }

    /// The section's status line.
    public struct RunStatus: Equatable, Sendable {
        public enum Level: Sendable, Equatable { case off, starting, running, warning, problem }
        public var level: Level
        public var title: String
        public var details: [String] = []
    }

    @ObservationIgnored public let app: AppModel
    @ObservationIgnored public let store: InputStripStore
    @ObservationIgnored private var applyTask: Task<Void, Never>?
    @ObservationIgnored private var permissionTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var startAfterConfirmation = false
    /// Last time each strip's input meter saw signal (for the "no signal" hint); polled by the view.
    @ObservationIgnored private var lastSignal: [UUID: Date] = [:]
    @ObservationIgnored private var runningSince: Date?
    @ObservationIgnored var now: () -> Date = { Date() }

    public private(set) var document: InputStripsDocument
    /// The input device being edited.
    public private(set) var deviceUID: String?
    public private(set) var runningDevices: Set<String> = []
    /// An apply is in flight (the switch shows "Starting…").
    public private(set) var isStarting = false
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
        migrateLegacyProcessedMic()
    }

    // MARK: Devices

    static func inputDevices(_ app: AppModel) -> [DeviceSummary] {
        app.environment.devices.devices().filter { $0.inputChannels > 0 && !MonitorPowerVirtualDevice.isVirtualDeviceUID($0.uid) }
    }

    /// Input devices to choose from (MonitorPower's own devices excluded).
    public var inputs: [DeviceSummary] { Self.inputDevices(app) }
    /// Output devices for headphone routes.
    public var outputs: [DeviceSummary] {
        app.environment.devices.devices().filter { $0.outputChannels > 0 && !MonitorPowerVirtualDevice.isVirtualDeviceUID($0.uid) }
    }
    public var device: DeviceSummary? { inputs.first { $0.uid == deviceUID } }
    public var config: InputDeviceStrips? { deviceUID.flatMap { document[deviceUID: $0] } }
    public var strips: [InputStrip] { config?.strips ?? [] }
    /// Live channel count (the saved one while the device is absent).
    public var channelCount: Int { device?.inputChannels ?? config?.channelCount ?? 0 }
    public var isRunning: Bool { deviceUID.map { runningDevices.contains($0) } ?? false }
    /// The driver is installed ("Other apps" can be chosen).
    public var isProcessedMicAvailable: Bool { app.environment.host.processedMic.isDriverInstalled }
    public var groupingProblems: [String] { InputStripGrouping.validate(strips, channelCount: channelCount).map(\.description) }
    public var unusedChannels: [Int] { InputStripGrouping.unusedChannels(strips, channelCount: channelCount) }

    /// Any running input device currently feeds "MonitorPower Mic".
    public var isProcessedMicRunning: Bool {
        runningDevices.contains { app.environment.host.inputFX.destinationStates(deviceUID: $0)[MonitorPowerVirtualDevice.micFeedUID] == .running }
    }

    public func selectDevice(_ uid: String?) {
        guard uid != deviceUID else { return }
        deviceUID = uid
        issues = []
        confirmation = nil
    }

    // MARK: Grouping

    public func applyPreset(_ preset: InputStripGrouping.Preset) {
        let before = Set(strips.map(\.id))
        edit { cfg in
            cfg.strips = InputStripGrouping.apply(preset, to: cfg.strips, channelCount: channelCount)
            for i in cfg.strips.indices where !before.contains(cfg.strips[i].id) && cfg.strips[i].routes.isEmpty {
                cfg.strips[i].routes = defaultRoutes()
            }
        }
        notice = preset == .allMono ? "One mono channel per input." : "Inputs grouped as stereo pairs."
    }

    /// New inputs go to other apps when the driver is installed (no acoustic path, nothing to confirm); headphones
    /// are always the user's explicit choice.
    func defaultRoutes() -> [InputStripRoute] {
        isProcessedMicAvailable ? [InputStripRoute(destination: .processedMic)] : []
    }

    public func addStrip(stereo: Bool) {
        guard let layout = InputStripGrouping.nextFreeLayout(stereo: stereo, in: strips, channelCount: channelCount) else {
            error = UserFacingError(title: "Inputs", message: stereo ? "There are no two free inputs left for a stereo pair." : "Every input is already in use.", recovery: nil)
            return
        }
        let copied = strips.first(where: { !$0.routes.isEmpty })?.routes.map { InputStripRoute(destination: $0.destination, levelDB: $0.levelDB, enabled: $0.enabled) }
        edit { $0.strips.append(InputStrip(layout: layout, routes: copied ?? defaultRoutes())) }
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
        notice = "Added \(d.name)" + (d.identifier.isApple ? "" : " (runs isolated, out of process)") + ". Click Edit… to set it up: most plug-ins do nothing audible at their default settings."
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

    // MARK: Destinations (the UI's two choices)

    /// The input is sent there (an enabled route of that kind exists).
    public func sends(_ id: UUID, to d: Destination) -> Bool {
        strips.first { $0.id == id }?.routes.contains { $0.enabled && Self.destination(of: $0) == d } ?? false
    }

    static func destination(of r: InputStripRoute) -> Destination {
        r.destination.kind == .processedMic ? .otherApps : .headphones
    }

    /// Routes to physical outputs ("My headphones"): monitor and (older) sidetone routes.
    public func headphoneRoutes(_ id: UUID) -> [InputStripRoute] {
        strips.first { $0.id == id }?.routes.filter { $0.destination.kind != .processedMic } ?? []
    }

    public func otherAppsRoute(_ id: UUID) -> InputStripRoute? {
        strips.first { $0.id == id }?.routes.first { $0.destination.kind == .processedMic }
    }

    /// Turns a destination on or off. On: re-enables existing routes of that kind or adds one (headphones: the
    /// first confirmed output, else the input device itself, else the first output the policy does not refuse).
    /// Off: disables them (device/level choices are kept).
    public func setSends(_ id: UUID, to d: Destination, _ on: Bool) {
        guard let s = strips.first(where: { $0.id == id }) else { return }
        let existing = s.routes.filter { Self.destination(of: $0) == d }
        if on && existing.isEmpty {
            switch d {
            case .otherApps:
                guard isProcessedMicAvailable else {
                    error = UserFacingError(title: "Other apps", message: "Install the optional MonitorPower audio driver to send an input to other apps (see the driver guide).", recovery: nil)
                    return
                }
                editStrip(id) { $0.routes.append(InputStripRoute(destination: .processedMic)) }
            case .headphones:
                guard let out = defaultHeadphoneOutput() else {
                    error = UserFacingError(title: "My headphones", message: "There is no headphone output to send to. Connect headphones (MonitorPower never plays inputs on speakers).", recovery: nil)
                    return
                }
                let ch = out.outputChannels >= 2 ? [0, 1] : [0]
                editStrip(id) { $0.routes.append(InputStripRoute(destination: .monitor(deviceUID: out.uid, channels: ch))) }
            }
        } else {
            editStrip(id) { s in for i in s.routes.indices where Self.destination(of: s.routes[i]) == d { s.routes[i].enabled = on } }
        }
        if !on, d == .otherApps { restoreDefaultInputIfNoLongerFed() }
    }

    func defaultHeadphoneOutput() -> DeviceSummary? {
        let confirmed = app.settings.settings.sidetoneConfirmations.map(\.uid)
        let outs = outputs
        if let c = outs.first(where: { confirmed.contains($0.uid) }) { return c }
        let host = app.environment.host.inputFX
        func refused(_ d: DeviceSummary) -> Bool {
            guard let t = host.traits(outputUID: d.uid) else { return false }
            if case .refused = policy.evaluate(t) { return true }
            return false
        }
        if let same = outs.first(where: { $0.uid == deviceUID }), !refused(same) { return same }
        return outs.first { !refused($0) }
    }

    // MARK: Routes (detail controls)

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
                error = UserFacingError(title: "Inputs", message: "There is no output device to send to.", recovery: nil)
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

    /// Starts this device's inputs, or asks for the microphone permission / a headphone confirmation first.
    public func start() { start(permissionChecked: false) }

    private func start(permissionChecked: Bool) {
        error = nil
        if app.safeMode { error = ErrorMapper.map(WizardRefusal.safeMode); return }
        guard let cfg = config, !cfg.strips.isEmpty else {
            error = UserFacingError(title: "Inputs", message: "Choose how to use the inputs first (all mono, stereo pairs, or add one).", recovery: nil)
            return
        }
        let problems = groupingProblems
        guard problems.isEmpty else {
            error = UserFacingError(title: "Inputs", message: problems.joined(separator: "\n"), recovery: nil)
            return
        }
        guard cfg.strips.contains(where: { $0.routes.contains(where: \.enabled) }) else {
            error = UserFacingError(title: "Inputs", message: isProcessedMicAvailable
                ? "Choose where at least one input goes: Other apps (MonitorPower Mic) or My headphones."
                : "Choose My headphones for at least one input.", recovery: nil)
            return
        }
        // T55: without the microphone permission every input is silent — say so instead of "running" silently.
        if !permissionChecked {
            switch app.environment.permissions.microphone() {
            case .denied:
                error = UserFacingError(title: "Microphone access is off",
                                        message: "MonitorPower may not use your inputs, so they would be silent. Allow MonitorPower in System Settings → Privacy & Security → Microphone, then turn this on again.",
                                        recovery: .openMicrophoneSettings)
                return
            case .notDetermined:
                isStarting = true
                let perms = app.environment.permissions
                permissionTask = Task { [weak self] in
                    let ok = await perms.requestMicrophone()
                    guard let self else { return }
                    self.isStarting = false
                    if ok { self.start(permissionChecked: true) } else {
                        self.error = UserFacingError(title: "Microphone access is off",
                                                     message: "Without it your inputs are silent. Allow MonitorPower in System Settings → Privacy & Security → Microphone.",
                                                     recovery: .openMicrophoneSettings)
                    }
                }
                return
            case .granted, .unknown:
                break
            }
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
        lastSignal = [:]
        runningSince = now()
        push(force: true)
    }

    public func stop() {
        guard let uid = deviceUID else { return }
        generation += 1
        startAfterConfirmation = false
        confirmation = nil
        isStarting = false
        let fedMic = sendsToOtherApps(document[deviceUID: uid])
        runningDevices.remove(uid)
        if fedMic { restoreDefaultInputIfNoLongerFed() }   // put the user's default input back before the feed stops
        app.environment.host.inputFX.stop(deviceUID: uid)
        issues = []
        runningSince = nil
        edit { $0.enabled = false }
    }

    /// Stops every input device that sends to other apps (the old processed-mic switch, ``ProcessedMicModel/stop()``).
    func stopProcessedMicDevices() {
        for uid in runningDevices where sendsToOtherApps(document[deviceUID: uid]) {
            app.environment.host.inputFX.stop(deviceUID: uid)
            runningDevices.remove(uid)
            if uid == deviceUID { issues = []; runningSince = nil }
        }
        generation += 1
    }

    private func sendsToOtherApps(_ cfg: InputDeviceStrips?) -> Bool {
        cfg?.strips.contains { $0.routes.contains { $0.enabled && $0.destination.kind == .processedMic } } ?? false
    }

    /// "MonitorPower Mic" was made the default input but nothing feeds it any more → put the previous default back.
    private func restoreDefaultInputIfNoLongerFed() {
        guard app.settings.settings.processedMic.madeDefault else { return }
        let stillFed = runningDevices.contains { uid in
            uid != deviceUID ? sendsToOtherApps(document[deviceUID: uid]) : (isRunning && sendsToOtherApps(config))
        }
        if !stillFed { app.processedMic.restoreDefaultInput() }
    }

    /// "I'm using headphones on this output": remembered (shared with the sidetone), then continue.
    public func confirmHeadphones() {
        guard let c = confirmation else { return }
        app.settings.update { s in
            let conf = LoudspeakerPolicy.Confirmation(c.traits)
            if !s.sidetoneConfirmations.contains(conf) { s.sidetoneConfirmations.append(conf) }
        }
        confirmation = nil
        if startAfterConfirmation { startAfterConfirmation = false; start(permissionChecked: true) } else if isRunning { push() }
    }

    public func cancelConfirmation() { confirmation = nil; startAfterConfirmation = false }

    /// Quit: stop every device.
    public func shutdown() {
        generation += 1
        app.environment.host.inputFX.stopAll()
        runningDevices = []
    }

    /// Waits for pending engine updates (tests).
    public func settled() async {
        await permissionTask?.value
        while let t = applyTask { await t.value; if applyTask == t { break } }
    }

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
        let refusedText = refused.map { "Not played: \($0). Inputs only play to headphones." }
        let host = app.environment.host.inputFX
        let options = InputFXSession.Options(allowPhysicalOutput: true, policy: policy)
        generation += 1
        let g = generation
        let previous = applyTask
        isStarting = force || isStarting
        applyTask = Task { [weak self] in
            await previous?.value
            guard let self, g == self.generation else { return }
            let result = await host.apply(eff, options: options)
            guard g == self.generation else { return }
            self.isStarting = false
            self.issues = refusedText + result.map { Self.describe($0, name: self.outputName($0.deviceUID)) }
            if host.isRunning(deviceUID: uid) { self.runningDevices.insert(uid) } else { self.runningDevices.remove(uid) }
            self.restoreDefaultInputIfNoLongerFed()
        }
    }

    static func describe(_ i: InputFXSession.Issue, name: String) -> String {
        switch i.kind {
        case .needsConfirmation: return "\(name): confirm that you are on headphones first (\(i.message))"
        case .refused: return "\(name) refused: \(i.message)"
        case .missingDevice, .failed: return i.message
        }
    }

    // MARK: Status and readouts

    /// The status line next to the On/Off switch (polled by the view: engine states are not observable).
    public var status: RunStatus {
        if isStarting { return RunStatus(level: .starting, title: "Starting…") }
        guard let uid = deviceUID else { return RunStatus(level: .off, title: "Off") }
        guard isRunning else {
            if config?.enabled == true, !issues.isEmpty { return RunStatus(level: .problem, title: "Couldn't start", details: issues) }
            return RunStatus(level: .off, title: "Off", details: confirmation == nil ? [] : ["Waiting for your headphone confirmation."])
        }
        let states = app.environment.host.inputFX.destinationStates(deviceUID: uid)
        var details: [String] = []
        var running: [String] = []
        for (dev, st) in states.sorted(by: { $0.key < $1.key }) {
            let name = dev == MonitorPowerVirtualDevice.micFeedUID ? "Other apps" : outputName(dev)
            switch st {
            case .running: running.append(name)
            case .idle: details.append("\(name): stopped.")
            case let .autoMuted(r): details.append("\(name) muted for safety: \(r). Turn the inputs off and on again once you are on headphones.")
            case let .waitingForDevice(u): details.append("\(name): waiting for \(u == uid ? (device?.name ?? config?.deviceName ?? "the input device") : outputName(u)) to come back.")
            case let .failed(r): details.append("\(name) stopped: \(r)")
            }
        }
        details += issues
        if running.isEmpty { return RunStatus(level: .problem, title: "Not playing anywhere", details: details) }
        let title = "On — playing to " + running.joined(separator: " and ")
        return RunStatus(level: details.isEmpty ? .running : .warning, title: title, details: details)
    }

    public func meters(_ stripID: UUID) -> [StripMeterReading]? {
        guard let uid = deviceUID, isRunning else { return nil }
        return app.environment.host.inputFX.meters(deviceUID: uid, stripID: stripID)
    }

    /// Raw input level (before level and plug-ins); also feeds the "no signal" hint.
    public func inputMeters(_ stripID: UUID) -> [StripMeterReading]? {
        guard let uid = deviceUID, isRunning else { return nil }
        let m = app.environment.host.inputFX.inputMeters(deviceUID: uid, stripID: stripID)
        if let m, m.contains(where: { $0.peakDB > Self.signalFloorDB }) { lastSignal[stripID] = now() }
        return m
    }

    /// Below this peak an input counts as silent (a quiet room through a mic preamp is far above it).
    static let signalFloorDB = -80.0
    static let noSignalAfter: TimeInterval = 3

    /// "Nothing arrives on In 1…" after 3 s of silence while running (call after ``inputMeters(_:)``).
    public func noSignalHint(_ stripID: UUID) -> String? {
        guard isRunning, let since = runningSince, let s = strips.first(where: { $0.id == stripID }) else { return nil }
        let last = lastSignal[stripID] ?? since
        guard now().timeIntervalSince(last) > Self.noSignalAfter else { return nil }
        let micDenied = app.environment.permissions.microphone() == .denied
        return micDenied
            ? "No signal: MonitorPower may not use the microphone. Allow it in System Settings → Privacy & Security → Microphone."
            : "No signal on \(s.layout.displayName). Check the cable, the input's gain knob, and that it's the right input."
    }

    /// "6.0 ms → Headphones · 5.3 ms → MonitorPower Mic" (chain + IO + device latencies), nil while stopped.
    public func latencyText(_ stripID: UUID) -> String? {
        guard let uid = deviceUID, isRunning else { return nil }
        let l = app.environment.host.inputFX.latency(deviceUID: uid, stripID: stripID)
        guard !l.isEmpty else { return nil }
        return l.map { String(format: "%.1f ms → %@", $0.totalMilliseconds, outputName($0.deviceUID)) }.joined(separator: " · ")
    }

    // MARK: Migration of the old processed-microphone route (T55)

    /// The old "Processed microphone" (`AppSettings.processedMic`: mic, channel(s), plug-ins) becomes an input of
    /// the same device sending to Other apps. Runs once: afterwards `processedMic.inputUID` is cleared (the old chain
    /// stays in the settings file as a backup). Never starts anything.
    func migrateLegacyProcessedMic() {
        let pm = app.settings.settings.processedMic
        guard let uid = pm.inputUID, !uid.isEmpty else { return }
        let chs = Array((pm.inputChannels.isEmpty ? [0] : pm.inputChannels).prefix(2)).map { max(0, $0) }
        let layout: InputStripLayout = chs.count == 2 && chs[0] != chs[1] ? .stereo(left: chs[0], right: chs[1]) : .mono(channel: chs[0])
        let dev = app.environment.devices.devices().first { $0.uid == uid }
        var cfg = document[deviceUID: uid]
            ?? InputDeviceStrips(deviceUID: uid, deviceName: dev?.name ?? uid, channelCount: max(dev?.inputChannels ?? 0, (layout.channels.max() ?? 0) + 1))
        let legacySlots = pm.chain?.slots ?? []
        var text: String
        if let i = cfg.strips.firstIndex(where: { $0.layout == layout || !Set($0.layout.channels).isDisjoint(with: layout.channels) }) {
            if !cfg.strips[i].routes.contains(where: { $0.destination == .processedMic }) {
                cfg.strips[i].routes.append(InputStripRoute(destination: .processedMic))
            }
            text = "Your processed microphone is now “\(cfg.strips[i].name)” below, sending to Other apps."
            if !legacySlots.isEmpty {
                if cfg.strips[i].chain?.slots.isEmpty ?? true {
                    cfg.strips[i].chain = PluginChainState(role: cfg.strips[i].chainRole, channelCount: cfg.strips[i].layout.width, slots: legacySlots)
                } else {
                    text += " It already had its own plug-ins, so your old microphone plug-ins (\(legacySlots.map(\.name).joined(separator: ", "))) were not added; add them again if you want them."
                }
            }
        } else {
            var s = InputStrip(name: "Microphone", layout: layout, routes: [InputStripRoute(destination: .processedMic)])
            if !legacySlots.isEmpty { s.chain = PluginChainState(role: s.chainRole, channelCount: layout.width, slots: legacySlots) }
            cfg.strips.append(s)
            text = "Your processed microphone is now the input “Microphone” below, sending to Other apps."
        }
        if pm.enabled { text += " Turn it on with the switch above." }
        var doc = document
        doc[deviceUID: uid] = cfg
        do { try store.save(doc) } catch {
            loadProblem = "Couldn't move the processed-microphone settings into the inputs (\(error.localizedDescription)); they are kept and tried again next time."
            return
        }
        document = doc
        app.settings.update { $0.processedMic.inputUID = nil; $0.processedMic.enabled = false }
        if inputs.contains(where: { $0.uid == uid }) { deviceUID = uid }
        notice = text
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
            self.error = ErrorMapper.map(error, context: "Couldn't save the input settings")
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

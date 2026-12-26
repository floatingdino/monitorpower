import Foundation
import RTAudio
import RTCore
import RTCurves
import RTEngine
import RTHost
import RTProfile
import Observation

/// What the resolver picked for the current output, for display.
public struct ActiveProfileInfo: Equatable, Sendable {
    public var output: OutputIdentity
    public var profile: Profile?
    public var bypassedByAssignment: Bool
    /// "Assigned to this device", "Default profile", …
    public var reason: String
    public var problem: String?
}

/// An additional stereo pair of the current output that is rendered (T25), for the menu.
public struct ActivePairInfo: Equatable, Sendable, Identifiable {
    public var id: ChannelPair { pair }
    public var pair: ChannelPair
    public var profile: Profile?
    public var bypassed: Bool
    public var problem: String?
}

/// Root app state (main actor). Owns the profile store, targets, mic calibrations, settings, the
/// AutoEq catalog and the correction engine with its attached `ProfileResolver` (T13: the engine
/// follows the default output and the resolver picks the profile for each device/data source).
///
/// Launch behaviour (T53): there is no master on/off. While the app runs the correction is active: the engine
/// starts on every launch once the first-run explanation of the System Audio Recording prompt was acknowledged
/// (never in safe mode). The menu's switch is the bypass (on = corrected, off = bypassed); bypass or quit to turn
/// the correction off. A failed start shows its error with a retry. Quitting stops the engine, which removes the tap: with `.mutedWhenTapped` the system is back to
/// normal playback immediately (a crash has the same effect — taps and private aggregates die with
/// the process). Nothing here ever changes default devices, volumes or sample rates.
@MainActor
@Observable
public final class AppModel {
    public let environment: AppEnvironment
    public let store: ProfileStore
    public let resolver: ProfileResolver
    public let targets: TargetLibrary
    public let micCals: MicCalLibrary
    public let settings: SettingsStore
    public let catalog: AutoEqCatalog
    /// The listener's "My hearing" layer (HL2): settings, switch, preview. Owns the resolver's render transform
    /// (tone trims, then the hearing layer).
    public let hearing: HearingModel

    /// Changes only when something other than the live values (counters, load, meters) does, so views that read it are
    /// not redrawn on every watchdog tick; read live values from `liveEngineStatus()`.
    public private(set) var engineStatus: EngineStatus = .stopped
    /// The engine is wanted running (set by a successful start, cleared by a failed start or a stop). Not persisted
    /// any more (T53): every launch starts the engine; `AppSettings.engineEnabled` is ignored.
    public private(set) var engineEnabled = false
    /// Bypass plays at the correction's loudness (T31, persisted; default on). Off = bit-transparent bypass.
    public private(set) var levelMatchedBypass: Bool
    /// What the user should know about the optional audio driver (T64), or nil.
    public private(set) var driverNotice: String?
    /// A start/stop is in progress.
    public private(set) var engineBusy = false
    /// Show the first-run explanation (before the System Audio Recording prompt).
    public private(set) var showFirstRunIntro = false
    public private(set) var currentOutput: OutputIdentity?
    public private(set) var activeProfile: ActiveProfileInfo?
    /// Enabled additional pairs of the current output (T25), sorted by channel.
    public private(set) var activePairs: [ActivePairInfo] = []
    public private(set) var profiles: [Profile] = []
    public private(set) var profileIssues: [String] = []
    public private(set) var assignments = AssignmentTable()
    public private(set) var outputs: [DeviceSummary] = []
    public var error: UserFacingError?
    /// What raised `error`, so it clears by itself once the problem is gone (the engine runs, a save succeeds).
    enum ErrorCondition: Hashable { case engine, assignments }
    @ObservationIgnored private var conditionalErrors = ConditionalErrors<ErrorCondition>()
    /// Bumped on every store change so dependent views refresh.
    public private(set) var storeRevision = 0

    /// Problems reported when the active profile's effects were loaded (missing plug-ins, rejected settings).
    public private(set) var effectsProblems: [String] = []
    /// The menu's "Hear yourself" switch (T68: over the inputs' "My headphones" sends).
    @ObservationIgnored public private(set) lazy var sidetone = SidetoneModel(app: self)
    /// Processed microphone for other apps (driver installed only).
    @ObservationIgnored public private(set) lazy var processedMic = ProcessedMicModel(app: self)
    /// Per-input realtime effects (T27).
    @ObservationIgnored public private(set) lazy var inputFX = InputFXModel(app: self)
    /// Global keyboard shortcuts (T36). Set by the app delegate (with the Carbon registrar); nil in tests/previews.
    @ObservationIgnored public var hotkeys: HotkeyModel?
    @ObservationIgnored private var effectsTask: Task<Void, Never>?
    @ObservationIgnored private var effectsGeneration = 0

    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var storeToken: UUID?
    @ObservationIgnored private var launched = false
    /// A start was refused because the default output was Roomtone's own virtual device: start as soon as a
    /// real output is the default (T53 — there is no switch to turn correction back on).
    @ObservationIgnored private var startWhenRealOutputAppears = false

    public init(environment: AppEnvironment) {
        self.environment = environment
        let paths = environment.paths
        let trash = environment.trash
        store = ProfileStore(directory: paths.support, now: environment.now, trash: { try trash.trash($0) })
        resolver = ProfileResolver(store: store)
        targets = TargetLibrary(directory: paths.targets)
        micCals = MicCalLibrary(directory: paths.micCalibrations)
        let settingsStore = SettingsStore(url: paths.settingsFile)
        settings = settingsStore
        // T35 + HL2: engines play fitted EQ + tone trims + the hearing layer (installed now, re-installed on every
        // hearing change).
        hearing = HearingModel(settings: settingsStore, resolver: resolver)
        catalog = AutoEqCatalog(configuration: AutoEqConfiguration(cacheDirectory: paths.autoEqCache),
                                transport: environment.autoEqTransport, now: environment.now)
        levelMatchedBypass = settings.settings.levelMatchedBypass
        environment.engine.setLevelMatchedBypass(levelMatchedBypass)
        environment.engine.attach(resolver: resolver)
    }

    public var safeMode: Bool { environment.safeMode }

    // MARK: Launch / shutdown

    /// Loads state, subscribes to engine/device/store changes and starts the engine (T53: always, once the first-run
    /// explanation was acknowledged; before that the menu shows the explanation). Never in safe mode.
    /// Returns once the start has finished.
    public func launch() async {
        guard !launched else { return }
        launched = true
        reloadStoreState()
        refreshDevices()
        let engine = environment.engine
        tasks.append(Task { [weak self] in
            for await s in engine.statusUpdates() {
                guard let self else { return }
                self.apply(status: s)
            }
        })
        // Subscribe now (not when the task first runs), so a change right after launch isn't missed.
        let deviceChanges = environment.devices.changes()
        tasks.append(Task { [weak self] in
            for await _ in deviceChanges {
                guard let self else { return }
                self.refreshDevices()
            }
        })
        storeToken = store.addObserver { [weak self] _ in
            Task { @MainActor in self?.reloadStoreState() }
        }
        if let p = settings.loadProblem { profileIssues.append(p) }
        await announceToDriver()   // T64: before anything looks for the driver's devices
        processedMic.launchCheck()
        guard !safeMode else { return }
        if settings.settings.introAcknowledged {
            await startEngine()
        } else {
            showFirstRunIntro = true
        }
    }

    /// Stops the engine synchronously (normal playback resumes) and cancels subscriptions.
    /// Called from `applicationWillTerminate` and the SIGTERM/SIGINT handler.
    public func shutdown() {
        // T68: "Hear yourself" is an input route now; the inputs stop below without changing their settings.
        processedMic.shutdown()
        environment.host.inputFX.stopAll()
        environment.engine.stop()
        environment.virtualDevices?.withdrawImmediately()   // T64: the driver's devices go away with the app
        for t in tasks { t.cancel() }
        tasks = []
        if let t = storeToken { store.removeObserver(t); storeToken = nil }
    }

    // MARK: Engine

    /// Starts or stops the engine. Starting before the first-run explanation was acknowledged shows the explanation
    /// instead (the System Audio Recording prompt appears on the first start). The menu no longer has an on/off
    /// switch (T53): it uses `setCorrected(_:)`; stopping is for tests and quitting.
    public func setEngineEnabled(_ on: Bool) async {
        if on {
            if !settings.settings.introAcknowledged {
                showFirstRunIntro = true
                return
            }
            await startEngine()
        } else {
            showFirstRunIntro = false
            await stopEngine()
        }
    }

    /// "Continue" on the first-run explanation: remember it, then start (this triggers the prompt).
    public func acknowledgeIntroAndStart() async {
        settings.update { $0.introAcknowledged = true }
        showFirstRunIntro = false
        await startEngine()
    }

    public func dismissIntro() { showFirstRunIntro = false }

    func startEngine() async {
        if safeMode {
            error = ErrorMapper.map(EngineFailure.safeMode)
            return
        }
        guard !engineBusy else { return }
        // T23: never try to correct "into" the driver's own virtual output (its fallback consumer isn't built).
        if let d = environment.devices.defaultOutput(), Self.isUncorrectableVirtualOutput(uid: d.uid) {
            engineEnabled = false
            startWhenRealOutputAppears = true
            conditionalErrors.raise(ErrorMapper.virtualOutputSelected(name: d.name), for: .engine, in: &error)
            refreshCurrentOutput()
            return
        }
        startWhenRealOutputAppears = false
        engineBusy = true
        engineStatus.phase = .starting
        let engine = environment.engine
        let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
            Result { try engine.start() }
        }.value
        engineBusy = false
        switch result {
        case .success:
            engineEnabled = true
            error = nil
            syncEffects(force: true)
        case .failure(let e):
            engineEnabled = false
            // The banner offers the fix (retry / settings); the menu switch retries too.
            conditionalErrors.raise(ErrorMapper.map(e, context: "Correction couldn't start"), for: .engine, in: &error)
        }
        apply(status: engine.status)
    }

    func stopEngine() async {
        guard !engineBusy else { return }
        engineBusy = true
        let engine = environment.engine
        await Task.detached(priority: .userInitiated) { engine.stop() }.value
        engineBusy = false
        engineEnabled = false
        apply(status: engine.status)
    }

    /// The menu's switch (T53): true while the correction is audible — the engine is wanted on (running, starting or
    /// waiting for a device) and not bypassed. A failed engine reads as off (the switch then retries).
    public var isCorrecting: Bool { (engineBusy || (engineEnabled && engineStatus.isActive)) && !engineStatus.bypassed }

    /// The menu's switch (T53). On: start the engine if it isn't running (first time: the first-run explanation
    /// instead; after a failure: a retry) and clear the bypass. Off: bypass. There is no master off.
    public func setCorrected(_ on: Bool) async {
        if on {
            if !engineEnabled || !engineStatus.isActive {
                await setEngineEnabled(true)
            }
            if engineEnabled { bypass = false }
        } else if engineEnabled {
            bypass = true
        }
    }

    /// Empty state of the menu (T54): the current output has no profile (and nothing else needs saying first), so the
    /// menu offers the setup assistant instead of the profile details.
    public var showsEmptyState: Bool {
        !showFirstRunIntro && error == nil && currentOutput != nil && activeProfile?.profile == nil
    }

    /// A/B bypass of the running correction.
    public var bypass: Bool {
        get { engineStatus.bypassed }
        set {
            environment.engine.bypass = newValue
            engineStatus.bypassed = newValue
        }
    }

    /// Level-matched (default) or bit-transparent bypass (T31). Persisted; applies at once (the gain ramps).
    public func setLevelMatchedBypass(_ on: Bool) {
        levelMatchedBypass = on
        settings.update { $0.levelMatchedBypass = on }
        environment.engine.setLevelMatchedBypass(on)
        engineStatus.levelMatchedBypass = on
    }

    /// Menu label of the bypass control.
    public var bypassLabel: String { levelMatchedBypass ? "Bypass (level-matched)" : "Bypass (compare with uncorrected)" }

    /// The engine's status read directly (meters, DSP load, counters; does not touch observed state).
    public func liveEngineStatus() -> EngineStatus { environment.engine.status }

    func apply(status s: EngineStatus) {
        let previous = engineStatus.phase
        if s.keepingLiveValues(of: engineStatus) != engineStatus { engineStatus = s }
        switch s.phase {
        case .failed(let f) where engineEnabled:
            // Only on entering the failure (or a different one), so a dismissed banner stays dismissed.
            if previous != s.phase { conditionalErrors.raise(ErrorMapper.map(f), for: .engine, in: &error) }
        case .running:
            // Correction is back (device returned, restart succeeded): the engine's error no longer applies.
            conditionalErrors.resolve(.engine, in: &error)
        default: break
        }
        refreshCurrentOutput()
    }

    // MARK: Recovery

    public func performRecovery(_ action: RecoveryAction) async {
        if let url = action.settingsURL { environment.urlOpener.open(url) }
        switch action {
        case .retryEngine:
            error = nil
            await startEngine()
        default: break
        }
    }

    // MARK: Devices and profiles

    /// True for the driver's visible "Roomtone Output" (`RoomtoneVirtualDevice.outputUID`): audio sent to it
    /// is not processed by anything yet (the fallback path is not built), so the engine must not correct into it.
    public static func isUncorrectableVirtualOutput(uid: String) -> Bool {
        CorrectionEngine.outputRefusalReason(forUID: uid) != nil
    }

    /// A warning while the current output is "Roomtone Output" (nil otherwise).
/// T64: tells the driver the app is running so it publishes "Roomtone Mic" / "Roomtone Output", and
    /// records what the user should know about the driver (out of date, not loaded, devices missing).
    private func announceToDriver() async {
        guard let presence = environment.virtualDevices else { return }
        do {
            let info = try await presence.announce()
            if info.needsUpdate {
                driverNotice = "The Roomtone audio driver is out of date: its devices stay visible when Roomtone is closed. Rerun Driver/install.sh to update it."
            } else if info.needsCoreAudioRestart {
                driverNotice = "The Roomtone audio driver is installed but not loaded yet. Restart your Mac, or rerun Driver/install.sh."
            } else {
                driverNotice = nil
            }
        } catch VirtualDevicePresenceError.driverNotInstalled {
            driverNotice = nil
        } catch {
            driverNotice = "The Roomtone audio devices didn't appear (\(error)). The processed microphone may be unavailable until you relaunch."
        }
    }

        public var virtualOutputNotice: String? {
        guard let out = currentOutput, Self.isUncorrectableVirtualOutput(uid: out.uid) else { return nil }
        return "The output is “\(out.name)”, Roomtone's own virtual device. Nothing processes audio sent to it yet (the fallback path is not built), so you may hear nothing. Pick your real output in System Settings → Sound."
    }

    public func refreshDevices() {
        outputs = environment.devices.devices().filter { $0.outputChannels > 0 }
        refreshCurrentOutput()
        if startWhenRealOutputAppears, !engineBusy, !safeMode,
           let d = environment.devices.defaultOutput(), !Self.isUncorrectableVirtualOutput(uid: d.uid) {
            startWhenRealOutputAppears = false
            error = nil
            Task { await startEngine() }
        }
    }

    func refreshCurrentOutput() {
        let out = engineStatus.output ?? environment.devices.defaultOutput()?.outputIdentity
        // Runs on every engine status (once a second): assign only what changed, or every view redraws each time.
        if currentOutput != out { currentOutput = out }
        guard let out else {
            if activeProfile != nil { activeProfile = nil }
            if !activePairs.isEmpty { activePairs = [] }
            return
        }
        let device = outputs.first { $0.uid == out.uid }
        // Identity (incl. the live data source) from the current output; pair information from the device list.
        var key = out.resolverOutput
        key.defaultPair = device?.defaultPair
        key.outputChannels = device?.outputChannels
        let pairs = resolver.resolvePairs(key).filter(\.enabled)
            .map { ActivePairInfo(pair: $0.pair, profile: $0.profile, bypassed: $0.bypassed || assignments.globalBypass, problem: $0.problem) }
        if activePairs != pairs { activePairs = pairs }
        let d = resolver.resolve(key)
        let info = ActiveProfileInfo(output: out, profile: d.profile, bypassedByAssignment: d.bypassed,
                                     reason: Self.describe(d.reason), problem: d.problem)
        let changed = info.profile?.id != activeProfile?.profile?.id || info.profile?.pluginChain != activeProfile?.profile?.pluginChain
        if activeProfile != info { activeProfile = info }
        if changed { syncEffects() }
    }

    /// Hands the active profile's plug-in chains to the engine (only while correction is wanted on). Serialised:
    /// each sync waits for the previous one; the newest wins.
    func syncEffects(force: Bool = false) {
        guard engineEnabled || force else { return }
        effectsGeneration += 1
        let g = effectsGeneration
        let previous = effectsTask
        let host = environment.host.effects, engine = environment.engine
        let profile = activeProfile?.profile
        effectsTask = Task { [weak self] in
            await previous?.value
            guard let self, g == self.effectsGeneration else { return }
            let problems = await host.applyLive(profile: profile, engine: engine)
            if g == self.effectsGeneration { self.effectsProblems = problems }
        }
    }

    /// Waits for pending effect syncs (tests).
    public func effectsSettled() async { await effectsTask?.value }

    static func describe(_ r: AssignmentTable.Resolution.Reason) -> String {
        switch r {
        case .globalBypass: return "Correction bypassed for all outputs"
        case .rule(let s):
            switch s {
            case .uidAndDataSource, .nameAndDataSource: return "Assigned to this output"
            case .uid, .name: return "Assigned to this device"
            }
        case .globalDefault: return "Default profile"
        case .noMatch: return "No profile assigned"
        }
    }

    public func reloadStoreState() {
        let (ps, issues) = store.loadAll()
        profiles = ps
        let (table, issue) = store.loadAssignments()
        assignments = table
        profileIssues = issues.map(\.description) + (issue.map { [$0.description] } ?? [])
            + targets.problems + micCals.problems
        storeRevision += 1
        refreshCurrentOutput()
    }

    public func profile(id: UUID?) -> Profile? { id.flatMap { i in profiles.first { $0.id == i } } }

    /// Assigns `profileID` (nil = explicitly no correction) to `output`. With `dataSourceOnly`
    /// the rule applies to the current data source only (e.g. headphones on the built-in output).
    /// The resolver re-resolves through the store observer, so a running engine switches at once.
    public func assign(_ profileID: UUID?, to output: OutputIdentity, dataSourceOnly: Bool = true) {
        do {
            try store.updateAssignments { $0.assign(profileID, to: output.match(dataSourceOnly: dataSourceOnly && output.dataSource != nil)) }
            conditionalErrors.resolve(.assignments, in: &self.error)
        } catch {
            conditionalErrors.raise(ErrorMapper.map(error, context: "Couldn't save the assignment"), for: .assignments, in: &self.error)
        }
        reloadStoreState()
    }

    /// Assign to the current output (the menu's profile picker).
    public func assignToCurrentOutput(_ profileID: UUID?) {
        guard let out = currentOutput else { return }
        assign(profileID, to: out, dataSourceOnly: true)
    }

    public func updateAssignments(_ body: (inout AssignmentTable) -> Void) {
        do {
            try store.updateAssignments { body(&$0) }
            conditionalErrors.resolve(.assignments, in: &self.error)
        } catch {
            conditionalErrors.raise(ErrorMapper.map(error, context: "Couldn't save assignments"), for: .assignments, in: &self.error)
        }
        reloadStoreState()
    }

    /// Saves a profile and optionally assigns it to an output.
    @discardableResult
    public func save(_ profile: Profile, assignTo output: OutputIdentity? = nil, dataSourceOnly: Bool = true) throws -> Profile {
        let saved = try store.save(profile)
        if let output {
            try store.updateAssignments { $0.assign(saved.id, to: output.match(dataSourceOnly: dataSourceOnly && output.dataSource != nil)) }
        }
        reloadStoreState()
        return saved
    }

    /// Moves a profile file to the Trash (the store's trash handler = `environment.trash`) and drops
    /// references to it.
    public func deleteProfile(id: UUID) throws {
        do {
            try store.delete(id: id, removeAssignments: true)
        } catch ProfileStoreError.profileNotFound(_) {
            try store.updateAssignments { $0.removeReferences(to: id) }
        }
        reloadStoreState()
    }

    // MARK: Plot

    /// Plot for the profile active on the current output.
    public var activePlot: PlotModel? {
        guard let p = activeProfile?.profile else { return nil }
        guard hearing.isActive(for: p) else { return Self.plot(for: p) }
        let hs = hearing.settings
        // HL3: the corrected curve includes the listener's hearing layer (left channel, like the rest of the plot).
        let layer = HearingLayering.filters(for: hs, kind: p.kind, sampleRate: p.fitRecipe?.sampleRate ?? HearingLayer.defaultSampleRate).left
        return Self.plot(for: p, adding: layer)
    }

    /// `plot(for:)` with extra filters (the hearing layer) added to the predicted / correction curve.
    static func plot(for p: Profile, adding extra: [PEQFilter]) -> PlotModel {
        guard !extra.isEmpty else { return plot(for: p) }
        let fs = p.fitRecipe?.sampleRate ?? HearingLayer.defaultSampleRate
        func plus(_ r: FrequencyResponse) -> FrequencyResponse {
            let e = FilterCascade.response(filters: extra, frequencies: r.frequencies, sampleRate: fs)
            return FrequencyResponse(frequencies: r.frequencies, magnitudeDB: zip(r.magnitudeDB, e.magnitudeDB).map(+))
        }
        if let m = p.measurements.first {
            let freqs = m.raw.frequencies
            let predicted = plus(m.predictedCorrected ?? Self.predicted(raw: m.raw, profile: p))
            return .response(raw: m.raw, target: p.targetCurve?.resampled(to: freqs) ?? p.targetCurve, predicted: predicted)
        }
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 24)
        return .correctionOnly(plus(p.response(on: grid)))
    }

    /// Raw vs target vs predicted when the profile has a measurement, else the EQ curve.
    public static func plot(for p: Profile) -> PlotModel {
        if let m = p.measurements.first {
            let freqs = m.raw.frequencies
            let predicted = m.predictedCorrected ?? Self.predicted(raw: m.raw, profile: p)
            return .response(raw: m.raw, target: p.targetCurve?.resampled(to: freqs) ?? p.targetCurve, predicted: predicted)
        }
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 24)
        return .correctionOnly(p.response(on: grid))
    }

    static func predicted(raw: FrequencyResponse, profile: Profile) -> FrequencyResponse {
        let eq = FilterCascade.response(filters: profile.filters, frequencies: raw.frequencies, sampleRate: 48_000)
        return FrequencyResponse(frequencies: raw.frequencies, magnitudeDB: zip(raw.magnitudeDB, eq.magnitudeDB).map(+))
    }

    // MARK: Child models

    public func makeWizard() -> MeasurementWizardModel { MeasurementWizardModel(app: self) }
    public func makeHeadphoneLibrary() -> HeadphoneLibraryModel { HeadphoneLibraryModel(app: self) }
    public func makeProfileManager() -> ProfileManagerModel { ProfileManagerModel(app: self) }
    public func makeEffects() -> EffectsModel { EffectsModel(app: self) }
    /// The guided "Calibrate a microphone" flow (T26).
    public func makeMicCalibrator() -> MicTransferCalibrationModel { MicTransferCalibrationModel(app: self) }

    // MARK: Mic calibrations

    /// Bumped whenever a calibration is added or assigned outside the wizard (the mic-calibration flow), so open
    /// windows (the wizard's mic-cal row) refresh.
    public private(set) var micCalRevision = 0

    /// Call after adding a file to `micCals` from another window.
    public func micCalibrationsChanged() { micCalRevision += 1 }

    /// Makes `id` the calibration of input device `uid` (what the wizard selects for that input) and clears its
    /// invert flag (the flow writes the mic's response, never the correction).
    public func assignMicCalibration(_ id: String, toInputUID uid: String) {
        settings.update { s in
            s.micCalibrationByInputUID[uid] = id
            s.invertedMicCalibrations.removeAll { $0 == id }
        }
        micCalRevision += 1
    }
}

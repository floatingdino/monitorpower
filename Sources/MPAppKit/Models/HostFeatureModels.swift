import Foundation
import MPAudio
import MPHost
import MPProfile
import Observation

// MARK: - Sidetone

/// "Hear yourself" (MPHost `Sidetone`): one toggle + gain, high-pass, mute, latency label.
///
/// Safety: the loudspeaker policy refuses speakers outright; on top of that the app plays the microphone to a
/// **physical** output only after the user explicitly confirmed that output (device + data source) as headphones —
/// even when the policy would already recognise it. Only then is `allowPhysicalOutput` set for that start.
/// A refusal after a device change auto-mutes (shown as ``SidetoneModel/autoMutedReason``).
@MainActor
@Observable
public final class SidetoneModel {
    /// A pending "Are you on headphones?" question.
    public struct ConfirmationRequest: Equatable, Sendable {
        public var traits: OutputDeviceTraits
        public var reason: String
        public var outputName: String { traits.dataSourceName.map { "\(traits.name) — \($0)" } ?? traits.name }
    }

    @ObservationIgnored public let app: AppModel
    @ObservationIgnored private var sidetone: SidetoneControlling?
    @ObservationIgnored private var stateToken: UUID?

    public private(set) var state: Sidetone.State = .off
    public private(set) var confirmation: ConfirmationRequest?
    public var error: UserFacingError?

    public init(app: AppModel) { self.app = app }

    public var settings: Sidetone.Settings { app.settings.settings.sidetone }
    public var isOn: Bool { sidetone?.isRunning ?? false }
    public var isMuted: Bool {
        switch state { case .muted, .autoMuted: return true; default: return false }
    }
    public var autoMutedReason: String? { if case let .autoMuted(r) = state { return r } else { return nil } }

    public var policy: LoudspeakerPolicy { LoudspeakerPolicy(confirmedHeadphones: Set(app.settings.settings.sidetoneConfirmations)) }

    /// The toggle.
    public func setEnabled(_ on: Bool) {
        if on { start() } else { stop() }
    }

    /// Evaluates the current output and starts, or asks for confirmation.
    public func start() {
        guard sidetone?.isRunning != true else { return }
        error = nil
        let probe = app.environment.host.sidetone.makeSidetone(settings: settings, policy: policy)
        guard let traits = probe.currentOutputTraits(), let verdict = probe.evaluateCurrentOutput() else {
            if app.safeMode { error = ErrorMapper.map(WizardRefusal.safeMode); return }
            error = UserFacingError(title: "Sidetone", message: "There is no output device.", recovery: nil)
            return
        }
        if case let .refused(r) = verdict {
            error = UserFacingError(title: "Sidetone refused", message: "\(r). Sidetone only plays to headphones.", recovery: nil)
            return
        }
        let physical = !traits.isVirtual
        let confirmed = app.settings.settings.sidetoneConfirmations.contains(LoudspeakerPolicy.Confirmation(traits))
        if physical && !confirmed {
            confirmation = ConfirmationRequest(traits: traits, reason: verdict.isAllowed
                ? "\(traits.name) looks like headphones. Confirm before your microphone is played to it."
                : verdict.reason)
            return
        }
        launch(allowPhysical: physical)
    }

    /// "I'm using headphones on this output": remembers the output, then starts.
    public func confirmHeadphones() {
        guard let c = confirmation else { return }
        app.settings.update { s in
            let conf = LoudspeakerPolicy.Confirmation(c.traits)
            if !s.sidetoneConfirmations.contains(conf) { s.sidetoneConfirmations.append(conf) }
        }
        confirmation = nil
        launch(allowPhysical: !c.traits.isVirtual)
    }

    public func cancelConfirmation() { confirmation = nil }

    /// Forget every confirmed output.
    public func forgetConfirmations() { app.settings.update { $0.sidetoneConfirmations = [] } }

    private func launch(allowPhysical: Bool) {
        var s = settings
        s.allowPhysicalOutput = allowPhysical
        let st = app.environment.host.sidetone.makeSidetone(settings: s, policy: policy)
        stateToken = st.addStateHandler { [weak self] newState in
            Task { @MainActor in self?.state = newState }
        }
        do {
            try st.start()
            sidetone = st
            state = st.state
        } catch {
            sidetone = nil
            state = .off
            self.error = ErrorMapper.map(error, context: "Sidetone")
        }
    }

    public func stop() {
        sidetone?.stop()
        sidetone = nil
        state = .off
    }

    public func setMuted(_ on: Bool) {
        guard let st = sidetone else { return }
        st.isMuted = on
        state = st.state
    }

    public func setGain(_ db: Double) {
        let g = max(-60, min(24, db))
        app.settings.update { $0.sidetone.gainDB = g }
        sidetone?.gainDB = g
    }

    public func setHighPass(_ hz: Double?) {
        app.settings.update { $0.sidetone.highPassHz = hz }
        sidetone?.highPassHz = hz
    }

    /// "4.0 ms" and guidance, while running.
    public var latency: Sidetone.LatencyReadout? { sidetone?.latencyReadout }
}

// MARK: - Processed microphone

/// Physical mic → input plug-ins → hidden Mic Feed → "MonitorPower Mic" for other apps (T18 driver).
///
/// Visible only when the driver is installed. "Use for all apps" (make MonitorPower Mic the default input) happens
/// only on an explicit click; the previous default input is remembered and restored on disable and quit, and at
/// launch when a crash left MonitorPower Mic as the default without the feed running (docs/driver.md).
@MainActor
@Observable
public final class ProcessedMicModel {
    @ObservationIgnored public let app: AppModel
    public private(set) var isRunning = false
    public var error: UserFacingError?
    public private(set) var notice: String?
    public private(set) var catalogue: [PluginDescriptor] = []

    public init(app: AppModel) { self.app = app }

    public var isAvailable: Bool { app.environment.host.processedMic.isDriverInstalled }
    public var settings: ProcessedMicSettings { app.settings.settings.processedMic }
    public var isDefaultInput: Bool { app.environment.host.defaultInput.defaultInputUID() == MonitorPowerVirtualDevice.micUID }

    /// Physical microphones to choose from (MonitorPower's own devices excluded).
    public var microphones: [DeviceSummary] {
        app.environment.devices.devices().filter { $0.inputChannels > 0 && !MonitorPowerVirtualDevice.isVirtualDeviceUID($0.uid) }
    }

    public func setInput(_ uid: String?) {
        app.settings.update { $0.processedMic.inputUID = uid; $0.processedMic.inputChannels = [0] }
        restartIfRunning()
    }

    public func setChannel(_ c: Int) {
        app.settings.update { $0.processedMic.inputChannels = [max(0, c)] }
        restartIfRunning()
    }

    public func setEnabled(_ on: Bool) { if on { start() } else { stop() } }

    public func start() {
        guard let uid = settings.inputUID else {
            error = UserFacingError(title: "Processed microphone", message: "Choose your microphone first.", recovery: nil)
            return
        }
        do {
            try app.environment.host.processedMic.start(inputUID: uid, channels: settings.inputChannels, chain: settings.chain)
            isRunning = true
            app.settings.update { $0.processedMic.enabled = true }
            error = nil
        } catch {
            isRunning = false
            self.error = ErrorMapper.map(error, context: "Processed microphone")
        }
    }

    /// Restores the previous default input first (if we changed it), then stops the feed.
    public func stop() {
        restoreDefaultInput()
        app.environment.host.processedMic.stop()
        isRunning = false
        app.settings.update { $0.processedMic.enabled = false }
    }

    /// Explicit user action: make "MonitorPower Mic" the system default input (feed must be running).
    public func makeDefaultInput() {
        guard isRunning else {
            error = UserFacingError(title: "Processed microphone", message: "Turn the processed microphone on first.", recovery: nil)
            return
        }
        let sw = app.environment.host.defaultInput
        let previous = sw.defaultInputUID()
        guard previous != MonitorPowerVirtualDevice.micUID else { return }
        do {
            try sw.setDefaultInput(uid: MonitorPowerVirtualDevice.micUID)
            app.settings.update { $0.processedMic.madeDefault = true; $0.processedMic.previousDefaultInputUID = previous }
            notice = "Apps using the system default input now get the processed microphone. Apps set to your mic directly still get the raw signal."
            error = nil
        } catch {
            self.error = ErrorMapper.map(error, context: "Couldn't change the default input")
        }
    }

    /// Puts back the default input we replaced (no-op if we did not change it).
    public func restoreDefaultInput() {
        let s = settings
        guard s.madeDefault else { return }
        let sw = app.environment.host.defaultInput
        if sw.defaultInputUID() == MonitorPowerVirtualDevice.micUID, let prev = s.previousDefaultInputUID {
            do { try sw.setDefaultInput(uid: prev) } catch {
                self.error = ErrorMapper.map(error, context: "Couldn't restore your default input")
                return
            }
        }
        app.settings.update { $0.processedMic.madeDefault = false; $0.processedMic.previousDefaultInputUID = nil }
        notice = nil
    }

    /// Launch check: MonitorPower Mic is the default but nothing feeds it (crash/force quit) → restore.
    public func launchCheck() {
        guard settings.madeDefault, !isRunning else { return }
        restoreDefaultInput()
    }

    /// Quit: restore the default, then stop.
    public func shutdown() {
        if isRunning || settings.madeDefault { stop() }
    }

    // MARK: Input chain (role "input"), edited as persisted state

    public func loadCatalogue() { catalogue = app.environment.host.effects.catalogue() }

    public var rows: [EffectRow] {
        ChainStateEditing.rows(settings.chain, position: nil, installed: Set(catalogue.map(\.identifier.stringValue)))
    }

    public func add(_ d: PluginDescriptor) { editChain { $0.slots.append(ChainStateEditing.newSlot(for: d)) } }
    public func remove(_ id: UUID) { editChain { $0.slots.removeAll { $0.id == id } } }
    public func move(_ id: UUID, by offset: Int) { editChain { ChainStateEditing.move(&$0, slot: id, by: offset) } }
    public func setBypass(_ id: UUID, _ on: Bool) { editChain { ChainStateEditing.update(&$0, slot: id) { $0.bypassed = on } } }

    private func editChain(_ body: (inout PluginChainState) -> Void) {
        var st = settings.chain ?? PluginChainState(role: PluginChainState.Role.input, channelCount: 1)
        body(&st)
        app.settings.update { $0.processedMic.chain = st.slots.isEmpty ? nil : st }
        restartIfRunning()
    }

    private func restartIfRunning() {
        guard isRunning, let uid = settings.inputUID else { return }
        do { try app.environment.host.processedMic.start(inputUID: uid, channels: settings.inputChannels, chain: settings.chain) }
        catch { isRunning = false; self.error = ErrorMapper.map(error, context: "Processed microphone") }
    }

    public var latencyMilliseconds: Double? { app.environment.host.processedMic.latencyMilliseconds }
}

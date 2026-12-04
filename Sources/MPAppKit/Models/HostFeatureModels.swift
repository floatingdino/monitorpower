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

// MARK: - Processed microphone (now an input route, T55)

/// "Other apps (MonitorPower Mic)" bookkeeping. Since T55 the processed microphone is not a separate route any more:
/// any input in the input section (``InputFXModel``) can send to "MonitorPower Mic" (the driver's hidden Mic Feed).
/// What stays here is the default-input switch: "Use MonitorPower Mic for all apps" only on an explicit click; the
/// previous default input is remembered and restored when nothing feeds the Mic any more, on quit, and at launch
/// when a crash left MonitorPower Mic as the default without a feed (docs/driver.md).
///
/// `setInput`/`start`/`stop` remain as a thin compatibility layer over ``InputFXModel`` (an input of that device
/// sending to Other apps).
@MainActor
@Observable
public final class ProcessedMicModel {
    @ObservationIgnored public let app: AppModel
    public var error: UserFacingError?
    public private(set) var notice: String?

    public init(app: AppModel) { self.app = app }

    /// The driver is installed.
    public var isAvailable: Bool { app.environment.host.processedMic.isDriverInstalled }
    public var settings: ProcessedMicSettings { app.settings.settings.processedMic }
    public var isDefaultInput: Bool { app.environment.host.defaultInput.defaultInputUID() == MonitorPowerVirtualDevice.micUID }
    /// An input currently feeds "MonitorPower Mic".
    public var isRunning: Bool { app.inputFX.isProcessedMicRunning }

    /// Physical microphones (MonitorPower's own devices excluded).
    public var microphones: [DeviceSummary] {
        app.environment.devices.devices().filter { $0.inputChannels > 0 && !MonitorPowerVirtualDevice.isVirtualDeviceUID($0.uid) }
    }

    /// Compatibility: selects `uid` in the input section.
    public func setInput(_ uid: String?) { app.inputFX.selectDevice(uid) }

    public func setEnabled(_ on: Bool) { if on { start() } else { stop() } }

    /// Compatibility: makes sure an input of the selected device sends to Other apps, then turns the inputs on.
    public func start() {
        let fx = app.inputFX
        guard isAvailable else {
            error = UserFacingError(title: "Other apps", message: "Install the optional MonitorPower audio driver first (see the driver guide).", recovery: nil)
            return
        }
        guard fx.deviceUID != nil else {
            error = UserFacingError(title: "Other apps", message: "Choose your microphone first.", recovery: nil)
            return
        }
        if !fx.strips.contains(where: { fx.sends($0.id, to: .otherApps) }) {
            if fx.strips.isEmpty { fx.addStrip(stereo: false) }
            if let first = fx.strips.first { fx.setSends(first.id, to: .otherApps, true) }
        }
        fx.start()
        error = fx.error
    }

    /// Restores the previous default input first (if we changed it), then stops the inputs that feed the Mic.
    public func stop() {
        restoreDefaultInput()
        app.inputFX.stopProcessedMicDevices()
    }

    /// Explicit user action: make "MonitorPower Mic" the system default input (an input must be feeding it).
    public func makeDefaultInput() {
        guard isRunning else {
            error = UserFacingError(title: "Other apps", message: "Turn on an input that goes to Other apps first.", recovery: nil)
            return
        }
        let sw = app.environment.host.defaultInput
        let previous = sw.defaultInputUID()
        guard previous != MonitorPowerVirtualDevice.micUID else { return }
        do {
            try sw.setDefaultInput(uid: MonitorPowerVirtualDevice.micUID)
            app.settings.update { $0.processedMic.madeDefault = true; $0.processedMic.previousDefaultInputUID = previous }
            notice = "Apps using the system default input now get your processed input. Apps set to your microphone directly still get the raw signal."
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

    /// Quit: restore the default (the inputs are stopped by the app's shutdown right after).
    public func shutdown() {
        restoreDefaultInput()
    }
}

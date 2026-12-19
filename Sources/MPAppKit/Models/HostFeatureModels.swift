import Foundation
import MPAudio
import MPHost
import MPProfile
import Observation

// MARK: - Sidetone ("Hear yourself", T68: a switch over the inputs' "My headphones" sends)

/// The menu's "Hear yourself" switch. Since T68 there is no separate dry sidetone engine any more: hearing yourself
/// is an input of the Microphones tab (``InputFXModel``) sending to **My headphones**, after that input's plug-ins.
/// This is a thin facade over ``InputFXModel/setHearYourself(_:)``: on = the headphone sends play (the inputs start
/// if needed, with the microphone permission and the one-time headphone confirmation; loudspeakers are refused);
/// off = the headphone sends are bypassed while "Other apps" keeps running. The switch and the tab's "My headphones"
/// ticks read the same state.
///
/// Migration: the old sidetone settings (`AppSettings.sidetone`: input channel, output, output channels, gain)
/// become the defaults of the first headphone send this switch creates; confirmed headphone outputs are shared.
/// Nothing starts at launch (the old sidetone never did either).
@MainActor
@Observable
public final class SidetoneModel {
    public typealias ConfirmationRequest = InputFXModel.ConfirmationRequest

    @ObservationIgnored public let app: AppModel

    public init(app: AppModel) { self.app = app }

    private var inputs: InputFXModel { app.inputFX }

    /// The switch's state (same as "an input goes to My headphones and runs").
    public var isOn: Bool { inputs.isHearingYourself }
    public var confirmation: ConfirmationRequest? { inputs.confirmation }
    /// A headphone output muted for safety (switched to speakers) — "Muted: …".
    public var autoMutedReason: String? { inputs.headphoneAutoMutedReason }
    /// Headphone sends that are on but not playing (refused output, failed device).
    public var problems: [String] { inputs.headphoneProblems }
    public var latencyText: String? { inputs.headphoneLatencyText }
    public var error: UserFacingError? {
        get { inputs.error }
        set { inputs.error = newValue }
    }

    public var policy: LoudspeakerPolicy { inputs.policy }

    /// The switch.
    public func setEnabled(_ on: Bool) { inputs.setHearYourself(on) }
    public func start() { setEnabled(true) }
    /// Turns hearing yourself off (the headphone sends; Other apps keep running).
    public func stop() { setEnabled(false) }

    public func confirmHeadphones() { inputs.confirmHeadphones() }
    public func cancelConfirmation() { inputs.cancelConfirmation() }
    public func forgetConfirmations() { inputs.forgetConfirmations() }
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
    /// A confirmation; clears itself after a few seconds (`NoticeTimer`).
    public private(set) var notice: String? {
        didSet { noticeTimer.shown(notice) { [weak self] in self?.notice = nil } }
    }
    @ObservationIgnored private let noticeTimer = NoticeTimer()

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

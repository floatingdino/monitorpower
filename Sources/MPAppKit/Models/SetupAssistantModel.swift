import Foundation
import Observation

/// First-run setup assistant (T33): three questions, a route to the right next window, and a readiness checklist.
///
/// It is read-only towards the system by construction: it reads permission state
/// (`PermissionProviding.microphone()` / `.systemAudioRecording()`, never `requestMicrophone()`), the device list, the
/// default output and hog-mode owners (`DeviceConditionProviding`). It never starts the engine, never plays or records,
/// never changes a device. The only writes are the "seen" flag and, on "Open Measure", the wizard's remembered
/// output/input (`AppSettings.lastMeasurementOutputUID/InputUID`).
@MainActor
@Observable
public final class SetupAssistantModel {
    public enum Step: Int, CaseIterable, Comparable, Sendable {
        case subject, microphone, output, summary

        public var title: String {
            switch self {
            case .subject: return "What"
            case .microphone: return "Microphone"
            case .output: return "Output"
            case .summary: return "Next step"
            }
        }

        public static func < (a: Step, b: Step) -> Bool { a.rawValue < b.rawValue }
    }

    /// Question 1: what is being corrected.
    public enum Subject: String, CaseIterable, Sendable {
        case speakers, headphones
    }

    /// Question 2: measurement microphone (USB, or XLR + interface) and its calibration file.
    public enum MicAnswer: String, CaseIterable, Sendable {
        case micWithCalibration, micWithoutCalibration, noMic

        public var hasMic: Bool { self != .noMic }
    }

    /// Where the assistant sends the user.
    public enum Destination: Equatable, Sendable {
        /// The Measure wizard (speakers + a measurement mic).
        case measure
        /// The Headphones (AutoEq) library.
        case headphoneLibrary
        /// "No mic yet" page for speakers: recommended mic, correction stays off until a measurement exists.
        case noMicSpeakers
        /// "No mic yet" page for headphones: the AutoEq path needs no mic.
        case noMicHeadphones

        /// Routing for every answer combination (nil until question 1 is answered). An unanswered mic question counts
        /// as "no mic yet" for speakers; headphones never need a mic.
        public static func route(subject: Subject?, mic: MicAnswer?) -> Destination? {
            switch (subject, mic) {
            case (nil, _): return nil
            case (.speakers?, .micWithCalibration?), (.speakers?, .micWithoutCalibration?): return .measure
            case (.speakers?, _): return .noMicSpeakers
            case (.headphones?, .noMic?): return .noMicHeadphones
            case (.headphones?, _): return .headphoneLibrary
            }
        }

        /// The window the primary button opens (nil = nothing to open, just close).
        public var windowID: String? {
            switch self {
            case .measure: return WindowID.wizard
            case .headphoneLibrary, .noMicHeadphones: return WindowID.headphones
            case .noMicSpeakers: return nil
            }
        }

        /// Measuring needs the microphone permission, matching rates and (ideally) a calibration file.
        public var measures: Bool { self == .measure }
    }

    /// One row of the readiness checklist.
    public struct ReadinessItem: Identifiable, Equatable, Sendable {
        public enum Kind: String, CaseIterable, Sendable {
            case systemAudioRecording, microphone, sampleRate, output, micCalibration
        }

        public enum State: String, Sendable {
            /// Fine.
            case ok
            /// Works, but worth fixing / will be asked later.
            case warning
            /// Blocks this route until fixed.
            case problem
            /// Can't be read (e.g. System Audio Recording in release builds).
            case unknown
            /// Doesn't apply to the chosen route.
            case notNeeded

            /// Failing items show their fix line.
            public var needsAttention: Bool { self == .warning || self == .problem || self == .unknown }
        }

        public var id: Kind { kind }
        public var kind: Kind
        public var title: String
        public var state: State
        /// One-line current state ("Allowed", "Output 48 kHz, input 44.1 kHz").
        public var detail: String
        /// One-line fix, for items that need attention.
        public var fix: String?
        /// Opens the right System Settings pane (permissions, Sound).
        public var action: RecoveryAction?

        public init(kind: Kind, title: String, state: State, detail: String, fix: String? = nil, action: RecoveryAction? = nil) {
            self.kind = kind; self.title = title; self.state = state; self.detail = detail; self.fix = fix; self.action = action
        }
    }

    @ObservationIgnored public let app: AppModel
    @ObservationIgnored private let conditions: DeviceConditionProviding

    public private(set) var step: Step = .subject
    public var subject: Subject?
    public var micAnswer: MicAnswer? {
        didSet { if micAnswer?.hasMic == true, inputUID == nil { inputUID = Self.preferredInput(in: inputs, settings: app.settings.settings) } }
    }
    /// The output the user listens on (question 3).
    public var outputUID: String?
    /// The input the measurement mic is connected to (asked with question 2 when there is a mic).
    public var inputUID: String?

    public private(set) var devices: [DeviceSummary] = []
    public private(set) var defaultOutput: DeviceSummary?
    public private(set) var microphonePermission: PermissionState = .unknown
    public private(set) var systemAudioPermission: PermissionState = .unknown
    /// Hog-mode owners of the default and chosen outputs, by UID (read on refresh).
    public private(set) var hogOwners: [String: HogModeOwner] = [:]
    /// Bumped on every refresh (mic-calibration state is read from non-observed settings).
    public private(set) var revision = 0
    /// The user skipped or finished; the window closes.
    public private(set) var isFinished = false

    public init(app: AppModel, conditions: DeviceConditionProviding) {
        self.app = app
        self.conditions = conditions
        refresh()
        outputUID = defaultOutput?.uid ?? outputs.first?.uid
    }

    // MARK: First run

    /// True until the assistant was shown once (persisted in `AppSettings.setupAssistantSeen`).
    public static func shouldAutoShow(_ settings: AppSettings) -> Bool { !settings.setupAssistantSeen }

    /// The window appeared: from now on it only opens from the menu.
    public func markShown() {
        app.settings.update { $0.setupAssistantSeen = true }
    }

    /// "Skip setup" (available on every step): close without doing anything else.
    public func skip() {
        markShown()
        isFinished = true
    }

    // MARK: Devices and permissions

    public var outputs: [DeviceSummary] { devices.filter { $0.outputChannels > 0 } }
    public var inputs: [DeviceSummary] { devices.filter { $0.inputChannels > 0 } }
    public var outputDevice: DeviceSummary? { devices.first { $0.uid == outputUID } }
    public var inputDevice: DeviceSummary? { devices.first { $0.uid == inputUID } }

    /// Re-reads devices, the default output, permission state and hog owners. Never prompts.
    public func refresh() {
        let env = app.environment
        devices = env.devices.devices()
        defaultOutput = env.devices.defaultOutput()
        microphonePermission = env.permissions.microphone()
        systemAudioPermission = env.permissions.systemAudioRecording()
        var hogs: [String: HogModeOwner] = [:]
        for uid in Set([defaultOutput?.uid, outputUID, inputUID].compactMap { $0 }) {
            if let h = conditions.hogModeOwner(uid: uid) { hogs[uid] = h }
        }
        hogOwners = hogs
        if let o = outputUID, !outputs.contains(where: { $0.uid == o }) { outputUID = defaultOutput?.uid ?? outputs.first?.uid }
        if let i = inputUID, !inputs.contains(where: { $0.uid == i }) { inputUID = Self.preferredInput(in: inputs, settings: app.settings.settings) }
        revision += 1
    }

    /// Keeps the checklist live: refreshes on every device/default/rate change until the calling task is cancelled
    /// (the view's `.task`).
    public func observeChanges() async {
        for await _ in app.environment.devices.changes() {
            if Task.isCancelled { return }
            refresh()
        }
    }

    static func preferredInput(in inputs: [DeviceSummary], settings: AppSettings) -> String? {
        if let i = settings.lastMeasurementInputUID, inputs.contains(where: { $0.uid == i }) { return i }
        return inputs.first(where: \.isDefaultInput)?.uid ?? inputs.first?.uid
    }

    // MARK: Navigation

    public var destination: Destination? { Destination.route(subject: subject, mic: micAnswer) }

    /// Whether "Next" is enabled on the current step.
    public var canAdvance: Bool {
        switch step {
        case .subject: return subject != nil
        case .microphone: return micAnswer != nil
        case .output: return outputUID != nil || outputs.isEmpty
        case .summary: return false
        }
    }

    public func next() {
        guard canAdvance, let n = Step(rawValue: step.rawValue + 1) else { return }
        step = n
        if n == .summary { refresh() }
    }

    public func back() {
        guard let p = Step(rawValue: step.rawValue - 1) else { return }
        step = p
    }

    /// Jumps to `target`; forward only through answered questions.
    public func goTo(_ target: Step) {
        while step < target && canAdvance { next() }
        if target < step { step = target }
    }

    /// The summary's primary button: returns the window to open (nil = just close). For the Measure route the
    /// chosen output and mic input become the wizard's preselection. Plays nothing, starts nothing.
    @discardableResult
    public func performPrimaryAction() -> String? {
        guard let d = destination else { skip(); return nil }
        if d == .measure {
            let out = outputUID, input = inputUID
            app.settings.update { s in
                if let out { s.lastMeasurementOutputUID = out }
                if let input { s.lastMeasurementInputUID = input }
            }
        }
        markShown()
        isFinished = true
        return d.windowID
    }

    /// The two routes, offered directly on the first step (T54: the menu's empty state opens the assistant, which must
    /// lead to "Measure speakers" or "Find headphones" without detours). Skips the remaining questions: remembers the
    /// default output for the wizard (speakers), marks the assistant seen and returns the window to open.
    @discardableResult
    public func takeShortcut(_ subject: Subject) -> String {
        self.subject = subject
        let d: Destination = subject == .speakers ? .measure : .headphoneLibrary
        if d == .measure, let out = outputUID {
            app.settings.update { $0.lastMeasurementOutputUID = out }
        }
        markShown()
        isFinished = true
        return d.windowID ?? WindowID.headphones
    }

    /// Title of a route's button ("Measure speakers", "Find headphones").
    public static func routeTitle(_ subject: Subject) -> String {
        subject == .speakers ? "Measure speakers" : "Find headphones"
    }

    /// Opens the System Settings pane for an item's fix (a URL open — no permission request).
    public func perform(_ action: RecoveryAction) {
        if let url = action.settingsURL { app.environment.urlOpener.open(url) }
    }

    // MARK: Readiness

    /// The checklist for the current answers (live: recomputed on every refresh).
    public var readiness: [ReadinessItem] {
        _ = revision
        let measures = destination?.measures ?? false
        return [systemAudioItem, microphoneItem(needed: measures), sampleRateItem(needed: measures), outputItem,
                micCalibrationItem(needed: measures)]
    }

    /// No item needs attention.
    public var allReady: Bool { !readiness.contains { $0.state.needsAttention } }

    private var systemAudioItem: ReadinessItem {
        let title = "System Audio Recording"
        switch systemAudioPermission {
        case .granted:
            return .init(kind: .systemAudioRecording, title: title, state: .ok, detail: "Allowed — correction can hear what apps play.")
        case .denied:
            return .init(kind: .systemAudioRecording, title: title, state: .problem, detail: "Not allowed — correction can't work.",
                         fix: "Turn on MonitorPower in Privacy & Security → Screen & System Audio Recording.",
                         action: .openSystemAudioRecordingSettings)
        case .notDetermined:
            return .init(kind: .systemAudioRecording, title: title, state: .warning, detail: "Not asked yet.",
                         fix: "macOS asks when correction first starts (after you click Continue in the menu).")
        case .unknown:
            return .init(kind: .systemAudioRecording, title: title, state: .unknown,
                         detail: "Can't be checked by this build (macOS has no public way to read it).",
                         fix: "If correction reports a missing permission, allow MonitorPower in Privacy & Security → Screen & System Audio Recording.",
                         action: .openSystemAudioRecordingSettings)
        }
    }

    private func microphoneItem(needed: Bool) -> ReadinessItem {
        let title = "Microphone"
        guard needed else {
            return .init(kind: .microphone, title: title, state: .notNeeded, detail: "Only needed to measure.")
        }
        switch microphonePermission {
        case .granted:
            return .init(kind: .microphone, title: title, state: .ok, detail: "Allowed.")
        case .denied:
            return .init(kind: .microphone, title: title, state: .problem, detail: "Not allowed — measurements would record silence.",
                         fix: "Turn on MonitorPower in Privacy & Security → Microphone.", action: .openMicrophoneSettings)
        case .notDetermined:
            return .init(kind: .microphone, title: title, state: .warning, detail: "Not asked yet.",
                         fix: "macOS asks when you click “Play test signal” in the Measure window.")
        case .unknown:
            return .init(kind: .microphone, title: title, state: .unknown, detail: "Couldn't be read.",
                         fix: "Check that MonitorPower is allowed in Privacy & Security → Microphone.", action: .openMicrophoneSettings)
        }
    }

    private func sampleRateItem(needed: Bool) -> ReadinessItem {
        let title = "Sample rates"
        guard needed else {
            return .init(kind: .sampleRate, title: title, state: .notNeeded, detail: "Only matters when measuring.")
        }
        guard let out = outputDevice else {
            return .init(kind: .sampleRate, title: title, state: .warning, detail: "No output chosen.", fix: "Pick the output you listen on.")
        }
        guard let input = inputDevice else {
            return .init(kind: .sampleRate, title: title, state: .warning, detail: "No input chosen.",
                         fix: "Pick the input your measurement mic is connected to.")
        }
        if out.uid == input.uid {
            return .init(kind: .sampleRate, title: title, state: .ok, detail: "Same device for output and mic (\(Self.rate(out.sampleRate))).")
        }
        if abs(out.sampleRate - input.sampleRate) < 0.5 {
            return .init(kind: .sampleRate, title: title, state: .ok, detail: "Output and mic input both at \(Self.rate(out.sampleRate)).")
        }
        return .init(kind: .sampleRate, title: title, state: .warning,
                     detail: "Output \(Self.rate(out.sampleRate)), mic input \(Self.rate(input.sampleRate)).",
                     fix: "Set both devices to the same rate in Audio MIDI Setup (Applications → Utilities).")
    }

    private var outputItem: ReadinessItem {
        let title = "Output"
        guard let def = defaultOutput else {
            return .init(kind: .output, title: title, state: .problem, detail: "No default output device.",
                         fix: "Pick an output in Sound settings.", action: .openSoundSettings)
        }
        if AppModel.isUncorrectableVirtualOutput(uid: def.uid) {
            return .init(kind: .output, title: title, state: .problem, detail: "The default output is “\(def.name)”, MonitorPower's own virtual device.",
                         fix: "Pick your real output in Sound settings.", action: .openSoundSettings)
        }
        for d in [def, outputDevice].compactMap({ $0 }) {
            if let h = hogOwners[d.uid] {
                return .init(kind: .output, title: title, state: .problem,
                             detail: "“\(d.name)” is used exclusively (hog mode) by \(h.displayName).",
                             fix: "Quit \(h.displayName) or turn off its exclusive-access option, then check again.")
            }
        }
        if Self.isAggregate(def) {
            let what = def.name.localizedCaseInsensitiveContains("multi-output") ? "a multi-output device" : "an aggregate device"
            return .init(kind: .output, title: title, state: .warning, detail: "The default output “\(def.name)” is \(what).",
                         fix: "Correction is made for one physical output: pick the interface or speakers themselves in Sound settings.",
                         action: .openSoundSettings)
        }
        if let chosen = outputDevice, chosen.uid != def.uid {
            return .init(kind: .output, title: title, state: .warning,
                         detail: "Correction follows the default output, which is “\(def.name)”, not “\(chosen.name)”.",
                         fix: "Make “\(chosen.name)” the output in Sound settings when you want it corrected.", action: .openSoundSettings)
        }
        return .init(kind: .output, title: title, state: .ok, detail: "“\(def.outputIdentity.displayName)” — not shared exclusively.")
    }

    private func micCalibrationItem(needed: Bool) -> ReadinessItem {
        let title = "Mic calibration file"
        guard needed else {
            return .init(kind: .micCalibration, title: title, state: .notNeeded, detail: "Only used when measuring with a mic.")
        }
        guard let input = inputDevice else {
            return .init(kind: .micCalibration, title: title, state: .warning, detail: "No mic input chosen.",
                         fix: "Pick the input your measurement mic is connected to.")
        }
        let s = app.settings.settings
        if let id = s.micCalibrationByInputUID[input.uid] {
            if let e = app.micCals.entry(id: id) {
                return .init(kind: .micCalibration, title: title, state: .ok, detail: "“\(e.displayName)” is used for \(input.name).")
            }
            return .init(kind: .micCalibration, title: title, state: .warning, detail: "The file chosen for \(input.name) is missing from the library.",
                         fix: "Import it again in the Measure window's mic calibration row.")
        }
        if micAnswer == .micWithoutCalibration {
            return .init(kind: .micCalibration, title: title, state: .warning,
                         detail: "No file: bass and mids are fine, the top octave can be off by a few dB.",
                         fix: "Import it later in the Measure window, or calibrate the mic against a reference (Measure window → No file? Calibrate a mic…).")
        }
        return .init(kind: .micCalibration, title: title, state: .warning, detail: "Not loaded for \(input.name) yet.",
                     fix: "Import the file in the Measure window's mic calibration row; it's remembered for this input.")
    }

    static func isAggregate(_ d: DeviceSummary) -> Bool {
        d.transport == "aggregate" || d.transport == "autoAggregate"
    }

    static func rate(_ hz: Double) -> String {
        let k = hz / 1000
        return k == k.rounded() ? String(format: "%.0f kHz", k) : String(format: "%.1f kHz", k)
    }
}

extension AppModel {
    /// The setup assistant (T33) over this app's services; hog-mode state is read live from Core Audio (read-only).
    public func makeSetupAssistant(conditions: DeviceConditionProviding = LiveDeviceConditions()) -> SetupAssistantModel {
        SetupAssistantModel(app: self, conditions: conditions)
    }

    /// Open the setup assistant by itself (first launch only).
    public var setupAssistantShouldAutoShow: Bool { SetupAssistantModel.shouldAutoShow(settings.settings) }
}

extension WindowID {
    /// First-run setup assistant (T33).
    public static let setupAssistant = "setup-assistant"
}

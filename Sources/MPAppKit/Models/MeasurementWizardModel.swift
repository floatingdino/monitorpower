import Foundation
import MPCore
import MPAudio
import MPCurves
import MPFit
import MPMeasure
import MPProfile
import Observation

/// The guided measurement: setup → level check → sweep(s) → result → fit → save → (verify).
///
/// Safety rules enforced here (and again by the audio runner / `PlayRecordSession`):
/// - nothing plays except from an explicit call (`playLevelCheck`, `measureNextPosition`, `runVerification`);
/// - every play uses the current level, capped by the ceiling (default −40 dBFS, raised by the user
///   in 6 dB steps up to the −6 dBFS hard maximum), passed as `maxOutputGainDB`;
/// - a physical (non-virtual) output requires `physicalOutputConfirmed`; only then is
///   `allowPhysicalOutput` set on the request;
/// - a clipping or silent level check blocks the sweep; an unusable measurement blocks the fit;
/// - the fit band is clamped to the measurement's trustworthy range unless the user turns that off.
@MainActor
@Observable
public final class MeasurementWizardModel {
    public enum Step: Int, CaseIterable, Comparable, Sendable {
        case setup, levelCheck, measure, result, fit, save, verify
        public static func < (a: Step, b: Step) -> Bool { a.rawValue < b.rawValue }
        public var title: String {
            switch self {
            case .setup: return "Setup"
            case .levelCheck: return "Level"
            case .measure: return "Measure"
            case .result: return "Result"
            case .fit: return "Fit"
            case .save: return "Save"
            case .verify: return "Verify"
            }
        }
    }

    @ObservationIgnored public let app: AppModel
    @ObservationIgnored private var audio: MeasurementAudioRunning { app.environment.audio }

    public private(set) var step: Step = .setup
    public private(set) var busy = false
    public private(set) var progress: Double = 0
    public private(set) var statusText: String?
    public var error: UserFacingError?

    // MARK: Setup
    public private(set) var devices: [DeviceSummary] = []
    public var outputUID: String? { didSet { if outputUID != oldValue { outputChanged() } } }
    public var outputChannels: Set<Int> = [0] { didSet { invalidateLevel() } }
    public var inputUID: String? { didSet { if inputUID != oldValue { inputChanged() } } }
    public var inputChannel: Int = 0 { didSet { invalidateLevel() } }
    /// Optional cable loopback input channel used as a timing reference.
    public var loopbackChannel: Int? { didSet { invalidateLevel() } }
    public var micCalID: String? { didSet { rememberMicCal() } }
    public var targetID: String = TargetCurve.harmanInRoom.id { didSet { targetChanged() } }
    /// Parametric controls applied when the selected target is a parametric room target.
    public var roomBassShelfDB: Double = 4
    public var roomTiltDBPerOctave: Double = -0.8
    public var positions: Int = 1
    public var sweepDuration: Double = 6
    public var physicalOutputConfirmed = false

    // MARK: Level
    public private(set) var levelDBFS: Double = AudioSafety.defaultCeilingDBFS
    public private(set) var ceilingDBFS: Double = AudioSafety.defaultCeilingDBFS
    public private(set) var lastReading: LevelReading?
    /// Continuous input meter (level step): mic channel first, then the loopback channel if any.
    public private(set) var liveInput: [InputLevelMeter.Level] = []
    public private(set) var liveMeterRunning = false
    @ObservationIgnored private var liveMeter: InputMeterControlling?
    @ObservationIgnored private var liveMeterTask: Task<Void, Never>?

    // MARK: Measure / result
    public private(set) var completed: [PositionMeasurement] = []
    public private(set) var outcome: MeasurementOutcome?

    // MARK: Fit
    public var preset: FitPreset = .room
    public var maxFilters: Int = 10
    public var maxBoostDB: Double = 3
    public var limitToUsableRange = true
    public private(set) var fit: FitResult?
    public private(set) var fitTarget: TargetCurve?

    // MARK: Save
    public var profileName = ""
    public var profileKind: Profile.Kind = .speakers
    public var assignToOutput = true
    public var assignToDataSourceOnly = true
    public private(set) var savedProfile: Profile?

    /// `Profile.unknownFields` key holding the measurement's `QualityReport`.
    public static let qualityFieldKey = "measurementQuality"

    // MARK: Verify
    public var verificationToleranceDB: Double = 3
    public private(set) var verification: VerificationOutcome?

    public init(app: AppModel) {
        self.app = app
        sweepDuration = app.settings.settings.sweepDuration
        refreshDevices()
        let s = app.settings.settings
        if let o = s.lastMeasurementOutputUID, outputs.contains(where: { $0.uid == o }) { outputUID = o }
        else { outputUID = outputs.first(where: \.isDefaultOutput)?.uid ?? outputs.first?.uid }
        if let i = s.lastMeasurementInputUID, inputs.contains(where: { $0.uid == i }) { inputUID = i }
        else { inputUID = inputs.first(where: \.isDefaultInput)?.uid ?? inputs.first?.uid }
        outputChanged(); inputChanged(); targetChanged()
    }

    // MARK: Devices

    public var outputs: [DeviceSummary] { devices.filter { $0.outputChannels > 0 } }
    public var inputs: [DeviceSummary] { devices.filter { $0.inputChannels > 0 } }
    public var outputDevice: DeviceSummary? { devices.first { $0.uid == outputUID } }
    public var inputDevice: DeviceSummary? { devices.first { $0.uid == inputUID } }
    public var outputIsPhysical: Bool { outputDevice.map { !$0.isVirtual } ?? false }

    public func refreshDevices() { devices = app.environment.devices.devices() }

    private func outputChanged() {
        physicalOutputConfirmed = false
        if let d = outputDevice { outputChannels = outputChannels.filter { $0 < d.outputChannels } }
        if outputChannels.isEmpty { outputChannels = [0] }
        invalidateLevel()
    }

    private func inputChanged() {
        stopLiveMeter()
        if let d = inputDevice, inputChannel >= d.inputChannels { inputChannel = 0 }
        if let uid = inputUID { micCalID = app.settings.settings.micCalibrationByInputUID[uid].flatMap { app.micCals.entry(id: $0)?.id } }
        invalidateLevel()
    }

    private func rememberMicCal() {
        guard let uid = inputUID else { return }
        app.settings.update { $0.micCalibrationByInputUID[uid] = micCalID }
    }

    private func targetChanged() {
        if let t = app.targets.curve(id: targetID) {
            preset = FitPreset.for(t.category)
            profileKind = preset == .headphone ? .headphones : .speakers
            maxBoostDB = preset == .headphone ? 6 : 3
            if case .parametric(let p) = t.shape, t.category == .room {
                roomBassShelfDB = p.bassShelfGainDB
                roomTiltDBPerOctave = p.tiltDBPerOctave
            }
        }
    }

    /// Changing anything that affects the signal path makes the last level reading stale.
    private func invalidateLevel() {
        if step <= .levelCheck { lastReading = nil }
    }

    /// The selected target, with parametric controls applied for parametric room targets.
    public var effectiveTarget: TargetCurve? {
        guard let t = app.targets.curve(id: targetID) else { return nil }
        if isParametricRoomTarget {
            guard case .parametric(let p) = t.shape, p.bassShelfGainDB != roomBassShelfDB || p.tiltDBPerOctave != roomTiltDBPerOctave else { return t }
            return TargetLibrary.customRoomTarget(bassShelfDB: roomBassShelfDB, tiltDBPerOctave: roomTiltDBPerOctave)
        }
        return t
    }

    public var isParametricRoomTarget: Bool {
        guard let t = app.targets.curve(id: targetID), t.category == .room, case .parametric = t.shape else { return false }
        return true
    }

    /// Import a target file and select it.
    public func importTarget(from url: URL) {
        do { targetID = try app.targets.importTarget(from: url).id } catch {
            self.error = ErrorMapper.map(error, context: "Couldn't import the target")
        }
    }

    /// Import a mic calibration file and select it for the current input.
    public func importMicCal(from url: URL) {
        do { micCalID = try app.micCals.importFile(url).id } catch {
            self.error = ErrorMapper.map(error, context: "Couldn't read the calibration file")
        }
    }

    // MARK: Validation

    /// Everything that blocks leaving setup (and any play), in plain language. Empty = OK.
    public var setupProblems: [WizardRefusal] {
        var out: [WizardRefusal] = []
        guard let o = outputDevice else { return [.noOutputSelected] }
        guard let i = inputDevice else { return [.noInputSelected] }
        if outputChannels.isEmpty { out.append(.noOutputChannels) }
        if let bad = outputChannels.first(where: { $0 >= o.outputChannels }) {
            out.append(.channelOutOfRange("Output channel \(bad + 1) doesn't exist on \(o.name)."))
        }
        if inputChannel >= i.inputChannels { out.append(.channelOutOfRange("Input channel \(inputChannel + 1) doesn't exist on \(i.name).")) }
        if let l = loopbackChannel {
            if l == inputChannel { out.append(.channelOutOfRange("The loopback channel must differ from the microphone channel.")) }
            if l >= i.inputChannels { out.append(.channelOutOfRange("Loopback channel \(l + 1) doesn't exist on \(i.name).")) }
        }
        if abs(o.sampleRate - i.sampleRate) > 0.5 { out.append(.sampleRateMismatch(output: o.sampleRate, input: i.sampleRate)) }
        if !o.isVirtual && !physicalOutputConfirmed { out.append(.physicalOutputNotConfirmed(deviceName: o.name)) }
        return out
    }

    public var canLeaveSetup: Bool { setupProblems.isEmpty && effectiveTarget != nil }

    // MARK: Navigation

    public func goTo(_ s: Step) {
        guard !busy else { return }
        switch s {
        case .setup: break
        case .levelCheck: guard canLeaveSetup else { return refuse(setupProblems.first ?? .noOutputSelected) }
        case .measure: guard canStartMeasuring else { return refuse(levelRefusal ?? .levelNotChecked) }
        case .result: guard outcome != nil else { return }
        case .fit: guard outcome?.isUsable == true else { return refuse(.measurementUnusable(outcome?.refusalReason ?? "no measurement")) }
        case .save, .verify: guard fit != nil else { return refuse(.noFit) }
        }
        error = nil
        if s != .levelCheck { stopLiveMeter() }
        step = s
    }

    public func back() {
        guard let prev = Step(rawValue: step.rawValue - 1), !busy else { return }
        if prev != .levelCheck { stopLiveMeter() }
        step = prev
    }

    // MARK: Live input meter

    /// Explicit user action: show the microphone level continuously (an input-only meter; nothing is played).
    /// May ask for the microphone permission once.
    public func startLiveMeter() async {
        guard !liveMeterRunning, let i = inputDevice else { return }
        do {
            try await ensureMicrophone()
            let channels = [inputChannel] + (loopbackChannel.map { [$0] } ?? [])
            let m = app.environment.host.inputMetering.makeMeter(deviceUID: i.uid, channels: channels)
            try await Task.detached(priority: .userInitiated) { try m.start() }.value
            liveMeter = m
            liveMeterRunning = true
            error = nil
            liveMeterTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    guard let self, let m = self.liveMeter else { return }
                    self.liveInput = m.read()
                }
            }
        } catch {
            self.error = ErrorMapper.map(error, context: "Input meter")
        }
    }

    public func stopLiveMeter() {
        liveMeterTask?.cancel()
        liveMeterTask = nil
        liveMeter?.stop()
        liveMeter = nil
        liveMeterRunning = false
        liveInput = []
    }

    /// Verdict for the live mic reading (same thresholds as the level check).
    public var liveVerdict: LevelReading.Verdict? {
        guard let l = liveInput.first else { return nil }
        if l.clipped || l.peakDBFS >= LevelReading.clipDBFS { return .clipping }
        if l.peakDBFS < LevelReading.noSignalDBFS { return .noSignal }
        if l.peakDBFS < LevelReading.lowDBFS { return .low }
        if l.peakDBFS >= LevelReading.hotDBFS { return .hot }
        return .good
    }

    private func refuse(_ r: WizardRefusal) { error = ErrorMapper.map(r) }

    // MARK: Level check

    public var canRaiseLevel: Bool { levelDBFS < ceilingDBFS }
    public var canRaiseCeiling: Bool { ceilingDBFS < AudioSafety.hardMaxDBFS }

    public func raiseLevel() { levelDBFS = AudioSafety.raisedLevel(levelDBFS, ceiling: ceilingDBFS); lastReading = nil }
    public func lowerLevel() { levelDBFS = AudioSafety.loweredLevel(levelDBFS); lastReading = nil }
    /// Explicitly allow louder playback (does not change the level itself).
    public func raiseCeiling() { ceilingDBFS = AudioSafety.raisedCeiling(ceilingDBFS) }

    /// The reading applies to the current level and signal path.
    public var readingIsCurrent: Bool { lastReading?.levelDBFS == levelDBFS }

    public var levelRefusal: WizardRefusal? {
        guard let r = lastReading, readingIsCurrent else { return .levelNotChecked }
        switch r.verdict {
        case .clipping: return .inputClipping
        case .noSignal: return .noInputSignal
        default: return nil
        }
    }

    public var canStartMeasuring: Bool { canLeaveSetup && levelRefusal == nil }

    /// Builds the guarded play request for the current setup and level.
    func makeRequest(tail: Double = 0.5) throws -> (PlayRecordRequest, DeviceSummary) {
        if let p = setupProblems.first { throw p }
        guard let o = outputDevice, let i = inputDevice else { throw WizardRefusal.noOutputSelected }
        let ceiling = AudioSafety.sessionCeiling(level: levelDBFS, ceiling: ceilingDBFS)
        guard ceiling <= AudioSafety.hardMaxDBFS else { throw WizardRefusal.levelAboveHardMaximum }
        let inputs = [inputChannel] + (loopbackChannel.map { [$0] } ?? [])
        let req = PlayRecordRequest(outputUID: o.uid, outputChannels: outputChannels.sorted(), inputUID: i.uid,
                                    inputChannels: inputs, sampleRate: o.sampleRate, maxOutputGainDB: ceiling,
                                    allowPhysicalOutput: !o.isVirtual && physicalOutputConfirmed, tailSeconds: tail)
        return (req, o)
    }

    /// Makes sure the microphone may be used (prompts once if undetermined).
    private func ensureMicrophone() async throws {
        if app.safeMode { throw WizardRefusal.safeMode }
        switch app.environment.permissions.microphone() {
        case .granted: return
        case .denied: throw WizardRefusal.microphonePermissionDenied
        case .notDetermined, .unknown:
            if !(await app.environment.permissions.requestMicrophone()) { throw WizardRefusal.microphonePermissionDenied }
        }
    }

    /// Explicit user action: play the 1 s level-check burst at the current level and read the input.
    public func playLevelCheck() async {
        guard !busy else { return }
        do {
            let (req, o) = try makeRequest(tail: 0.3)
            try await ensureMicrophone()
            busy = true; statusText = "Playing test signal at \(Fmt.dbfs(levelDBFS))…"
            defer { busy = false; statusText = nil }
            let signal = WizardAnalysis.levelCheckSignal(sampleRate: o.sampleRate, levelDBFS: levelDBFS)
            let take = try await audio.playRecord(req, signal: signal)
            guard let mic = take.recording.first else { throw MeasurementError.emptyInput }
            lastReading = LevelReading.evaluate(recording: mic, loopback: take.recording.count > 1 ? take.recording[1] : nil,
                                                levelDBFS: levelDBFS)
            error = nil
        } catch {
            self.error = ErrorMapper.map(error, context: "Level check")
        }
    }

    // MARK: Measuring

    public var nextPosition: Int { completed.count + 1 }
    public var allPositionsDone: Bool { completed.count >= positions }

    /// Explicit user action: sweep the next microphone position. When all positions are done the
    /// result is combined and the wizard moves to `.result`.
    public func measureNextPosition() async {
        guard !busy else { return }
        guard canStartMeasuring else { return refuse(levelRefusal ?? setupProblems.first ?? .levelNotChecked) }
        if step < .measure { step = .measure }
        do {
            let (req, o) = try makeRequest(tail: 0.5)
            try await ensureMicrophone()
            stopLiveMeter()
            let sweep = LogSweep(config: WizardAnalysis.sweepConfig(sampleRate: o.sampleRate, levelDBFS: levelDBFS, duration: sweepDuration))
            busy = true
            statusText = positions > 1 ? "Measuring position \(nextPosition) of \(positions)…" : "Measuring…"
            defer { busy = false; statusText = nil; progress = 0 }
            let seconds = Double(sweep.playback.count) / o.sampleRate + req.tailSeconds
            let ticker = startProgress(seconds: seconds)
            defer { ticker.cancel() }
            let take = try await audio.playRecord(req, signal: sweep.playback)
            let micCal = app.micCals.entry(id: micCalID)?.calibration
            let measured = try await Task.detached(priority: .userInitiated) {
                try WizardAnalysis.analyze(take: take, sweep: sweep, micCal: micCal)
            }.value
            completed.append(measured)
            app.settings.update {
                $0.lastMeasurementOutputUID = o.uid
                $0.lastMeasurementInputUID = self.inputUID
                $0.sweepDuration = self.sweepDuration
            }
            if allPositionsDone {
                let positionsDone = completed
                outcome = try await Task.detached { try WizardAnalysis.combine(positionsDone, sampleRate: o.sampleRate) }.value
                fit = nil; savedProfile = nil; verification = nil
                step = .result
            }
            error = nil
        } catch {
            self.error = ErrorMapper.map(error, context: "Measurement")
        }
    }

    /// Discards the measurements and returns to the level step.
    public func measureAgain() {
        guard !busy else { return }
        completed = []; outcome = nil; fit = nil; savedProfile = nil; verification = nil
        step = .levelCheck
        lastReading = nil
    }

    private func startProgress(seconds: Double) -> Task<Void, Never> {
        progress = 0
        let start = Date()
        return Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard let self else { return }
                self.progress = min(1, Date().timeIntervalSince(start) / max(seconds, 0.1))
            }
        }
    }

    // MARK: Fit

    /// The configuration the fit will use (band clamped to the usable range by default).
    public var fitConfig: FitConfig? {
        guard let o = outcome else { return nil }
        return WizardAnalysis.fitConfig(preset: preset, maxFilters: maxFilters, maxBoostDB: maxBoostDB,
                                        sampleRate: o.sampleRate, usableRange: o.usableRange,
                                        clampToUsable: limitToUsableRange)
    }

    public func runFit() async {
        guard !busy else { return }
        guard let o = outcome, o.isUsable else { return refuse(.measurementUnusable(outcome?.refusalReason ?? "no measurement")) }
        guard let target = effectiveTarget, let cfg = fitConfig else { return }
        busy = true; statusText = "Fitting…"
        defer { busy = false; statusText = nil }
        let measurement = o.response
        let targetResponse = target.response(on: measurement.frequencies)
        fit = await Task.detached(priority: .userInitiated) {
            PEQFitter.fit(measurement: measurement, target: targetResponse, config: cfg)
        }.value
        fitTarget = target
        savedProfile = nil; verification = nil
        if profileName.isEmpty || profileName.hasSuffix(" (measured)") {
            profileName = "\(outputDevice?.name ?? "Speakers") (measured)"
        }
        if step < .fit { step = .fit }
    }

    // MARK: Save

    /// Saves the fitted profile (with measurement + target snapshots) and assigns it to the measured output.
    public func saveProfile() {
        guard let fit, let o = outcome, let target = fitTarget else { return refuse(.noFit) }
        let targetResponse = target.response(on: o.response.frequencies)
        let snapshot = MeasurementSnapshot(label: o.positions.count > 1 ? "\(o.positions.count)-position average" : "Listening position",
                                           date: app.environment.now(), raw: o.response, predictedCorrected: fit.predicted)
        var notes = "Fitted to \(target.displayName) over \(Fmt.range(fit.band)); RMS error \(Fmt.db(fit.before.rmsDB, decimals: 2, unit: "")) → \(Fmt.db(fit.after.rmsDB, decimals: 2, unit: "")) dB."
        if let mic = app.micCals.entry(id: micCalID) { notes += " Mic calibration: \(mic.id)." }
        var profile = Profile(name: profileName.isEmpty ? "Measured profile" : profileName, kind: profileKind,
                              filters: fit.filters, preampDB: fit.preampDB, targetID: target.id,
                              targetCurve: targetResponse, measurements: [snapshot], notes: notes, source: .measured)
        // The worst position's quality report (Codable since T20), kept with the profile for later review.
        if let worst = o.positions.max(by: { $0.quality.verdict < $1.quality.verdict })?.quality,
           let json = try? JSONValue(encoding: worst) {
            profile.unknownFields[Self.qualityFieldKey] = json
        }
        let assignTo = assignToOutput ? outputDevice?.outputIdentity : nil
        do {
            savedProfile = try app.save(profile, assignTo: assignTo, dataSourceOnly: assignToDataSourceOnly)
            step = .save
            error = nil
        } catch {
            self.error = ErrorMapper.map(error, context: "Couldn't save the profile")
        }
    }

    // MARK: Verify

    /// Explicit user action: play the sweep with the correction applied and compare with the target.
    public func runVerification() async {
        guard !busy else { return }
        guard let fit, let target = fitTarget, let o = outcome else { return refuse(.noFit) }
        do {
            let (req, dev) = try makeRequest(tail: 0.5)
            try await ensureMicrophone()
            let sweep = LogSweep(config: WizardAnalysis.sweepConfig(sampleRate: dev.sampleRate, levelDBFS: levelDBFS, duration: sweepDuration))
            let signal = WizardAnalysis.correctedPlayback(sweep, eq: EQSettings(preampDB: fit.preampDB, filters: fit.filters))
            busy = true; statusText = "Verifying through the correction…"
            defer { busy = false; statusText = nil; progress = 0 }
            let ticker = startProgress(seconds: Double(signal.count) / dev.sampleRate + req.tailSeconds)
            defer { ticker.cancel() }
            let take = try await audio.playRecord(req, signal: signal)
            let micCal = app.micCals.entry(id: micCalID)?.calibration
            let tolerance = verificationToleranceDB
            let band = fit.band
            let predicted = fit.predicted
            verification = try await Task.detached(priority: .userInitiated) {
                let m = try WizardAnalysis.analyze(take: take, sweep: sweep, micCal: micCal)
                return WizardAnalysis.verify(response: m.response, target: target, band: band, predicted: predicted,
                                             toleranceDB: tolerance, quality: m.quality.verdict)
            }.value
            _ = o
            step = .verify
            error = nil
        } catch {
            self.error = ErrorMapper.map(error, context: "Verification")
        }
    }

    // MARK: Plots

    public var resultPlot: PlotModel? {
        guard let o = outcome else { return nil }
        let t = effectiveTarget?.response(on: o.response.frequencies)
        return .response(raw: o.response, target: t, predicted: nil, usableRange: o.usableRange)
    }

    public var fitPlot: PlotModel? {
        guard let o = outcome, let fit else { return nil }
        return .response(raw: o.response, target: fit.alignedTarget, predicted: fit.predicted, usableRange: fit.band)
    }

    public var verificationPlot: PlotModel? {
        guard let v = verification, let fit else { return nil }
        return .response(raw: nil, target: fit.alignedTarget, predicted: fit.predicted, verification: v.response, usableRange: v.band)
    }
}

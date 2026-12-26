import Foundation
import RTCore
import RTAudio
import RTCurves
import RTFit
import RTMeasure
import RTProfile
import Observation

/// The guided measurement: setup → level check → (subwoofer's own controls) → sweep(s) → result → fit → (subwoofer) →
/// save → (verify).
///
/// Safety rules enforced here (and again by the audio runner / `PlayRecordSession`):
/// - nothing plays except from an explicit call (`playLevelCheck`, `measureNextPosition`, `runVerification`);
/// - every play uses the current level (changed in 3 dB or, optionally, 1 dB steps), capped by the ceiling
///   (default −40 dBFS, raised by the user in 6 dB steps up to the −6 dBFS hard maximum), passed as `maxOutputGainDB`;
/// - a physical (non-virtual) output requires `physicalOutputConfirmed`; only then is
///   `allowPhysicalOutput` set on the request;
/// - a clipping or silent level check blocks the sweep; an unusable measurement blocks the fit;
/// - the fit band is clamped to the measurement's trustworthy range unless the user turns that off.
///
/// T23: sweeps up to 30 s with 1–8 synchronously averaged repeats; separate left/right calibration
/// (each speaker channel swept on its own, plus an optional loopback output that is always driven), fitted
/// per channel or as one linked correction, level-matched, saved as one profile with per-channel EQ.
@MainActor
@Observable
public final class MeasurementWizardModel {
    /// One correction for the ticked channels, or each speaker measured and corrected on its own.
    public enum CalibrationMode: String, CaseIterable, Identifiable, Sendable {
        case together, leftRight
        public var id: String { rawValue }
        public var displayName: String {
            self == .together ? "All ticked channels together (one correction)" : "Left and right speakers separately"
        }
    }

    public enum Step: Int, CaseIterable, Comparable, Sendable {
        case setup, levelCheck, subwooferSetup, measure, result, fit, subwoofer, save, verify
        public static func < (a: Step, b: Step) -> Bool { a.rawValue < b.rawValue }
        public var title: String {
            switch self {
            case .setup: return "Setup"
            case .levelCheck: return "Level"
            case .subwooferSetup: return "Sub setup"
            case .measure: return "Measure"
            case .result: return "Result"
            case .fit: return "Fit"
            case .subwoofer: return "Subwoofer"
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
    /// The selected calibration file stores the correction rather than the response (remembered per file).
    public var micCalInverted = false { didSet { rememberInversion() } }
    /// Together (the ticked `outputChannels`) or left/right separately (`leftSpeakerChannel`/`rightSpeakerChannel`).
    public var calibrationMode: CalibrationMode = .together { didSet { if calibrationMode != oldValue { invalidateLevel() } } }
    /// Output channel of the left speaker (left/right mode).
    public var leftSpeakerChannel: Int = 0 { didSet { invalidateLevel() } }
    /// Output channel of the right speaker (left/right mode).
    public var rightSpeakerChannel: Int = 1 { didSet { invalidateLevel() } }
    /// Output channel wired to the loopback cable; driven together with each speaker in left/right mode.
    public var loopbackOutputChannel: Int? { didSet { invalidateLevel() } }
    public var targetID: String = TargetCurve.harmanInRoom.id { didSet { targetChanged() } }
    /// Parametric controls applied when the selected target is a parametric room target.
    public var roomBassShelfDB: Double = 4
    public var roomTiltDBPerOctave: Double = -0.8
    /// Number of microphone spots (1 = "centre only"; the wizard offers 1, 3, 5, 9; clamped to 1…9). Lowering it drops
    /// the takes of spots beyond the new count.
    public var positions: Int = 1 { didSet { positionsChanged(from: oldValue) } }
    public var sweepDuration: Double = 6
    /// Back-to-back sweeps per pass, synchronously averaged (1…8).
    public var sweepRepeats: Int = 1
    public var physicalOutputConfirmed = false

    // MARK: Level
    public private(set) var levelDBFS: Double = AudioSafety.defaultCeilingDBFS
    public private(set) var ceilingDBFS: Double = AudioSafety.defaultCeilingDBFS
    public private(set) var lastReading: LevelReading?
    /// Level buttons move in 1 dB (on) or 3 dB (off) steps. The ceiling and the −6 dBFS hard maximum are unchanged.
    public var fineLevelSteps = false
    /// Continuous input meter (level step): mic channel first, then the loopback channel if any.
    public private(set) var liveInput: [InputLevelMeter.Level] = []
    public private(set) var liveMeterRunning = false
    @ObservationIgnored private var liveMeter: InputMeterControlling?
    @ObservationIgnored private var liveMeterTask: Task<Void, Never>?

    // MARK: Measure / result
    /// T34: the measured spots, in spot order (one take per spot; a redo replaces it).
    public private(set) var takes: [PositionTake] = []
    /// T34: spots the user dropped (skipped); measuring one again brings it back.
    public private(set) var droppedSpots: Set<Int> = []
    /// The (left speaker's, in left/right mode) measurements, in spot order.
    public var completed: [PositionMeasurement] { takes.map(\.left) }
    /// The (left speaker's, in left/right mode) combined measurement: the running average while measuring.
    public private(set) var outcome: MeasurementOutcome?
    /// Right speaker's positions and combined measurement (left/right mode only).
    public var completedRight: [PositionMeasurement] { takes.compactMap(\.right) }
    public private(set) var rightOutcome: MeasurementOutcome?
    /// T43: the user's choice for the "Align arrival times" option (nil = default: on only when the estimate is
    /// reliable). See `arrivalAlignment` / `appliesArrivalAlignment` (ChannelAlignmentModel.swift).
    public var arrivalAlignmentChoice: Bool?

    // MARK: Moving mic (T38) — state; behaviour in the "Moving mic" section below
    /// Stepped sweep positions (T34) or one moving-mic average (T38). Switching discards the measurement so far.
    public var measureMethod: MeasureMethod = .positions { didSet { if measureMethod != oldValue { methodChanged() } } }
    /// Moving-mic capture per speaker, seconds (offered: 20, 25, 30).
    public var movingMicSeconds: Double = MovingMicPlan.defaultSeconds
    /// A moving-mic capture is playing.
    public private(set) var movingMicRunning = false
    /// Noise played so far in this capture, seconds (all speakers), and the total planned.
    public private(set) var movingMicElapsed: Double = 0
    public private(set) var movingMicTotal: Double = 0
    /// Each speaker's running average (mic-calibrated, uncorrected for SNR), updated after every capture segment.
    public private(set) var movingMicLive: [FrequencyResponse] = []
    /// The finished moving-mic results (left/right mode: left, right), nil-free only after a completed capture.
    public private(set) var movingMicResults: [MovingMicResult] = []
    @ObservationIgnored private var movingMicStopRequested = false

    // MARK: Fit
    public var preset: FitPreset = .room
    public var maxFilters: Int = 10
    public var maxBoostDB: Double = 3
    public var limitToUsableRange = true
    /// T77: let the fit use one broad tilt filter.
    public var allowTilt = false
    /// The fit (the left channel's in left/right mode).
    public private(set) var fit: FitResult?
    public private(set) var fitTarget: TargetCurve?
    /// The settings and usable range the last fit ran with, stored with the profile so it can be refitted
    /// to another target without recalibrating (T28).
    public private(set) var fitSettings: CalibrationFit.Settings?
    private var fitUsableRange: ClosedRange<Double>?
    /// Left/right mode: one fit per channel, or one linked fit from their average.
    public var stereoFitMode: StereoFit.Mode = .separate
    /// Left/right mode: both channels' fits, level match and shared preamp.
    public private(set) var stereoFit: StereoFit.Result?
    /// T83: also fit the opt-in phase correction (off by default). It needs at least three sweep positions per
    /// speaker; `phaseCorrectionStatus` says what came of it.
    public var phaseCorrectionEnabled = false {
        didSet {
            guard phaseCorrectionEnabled != oldValue else { return }
            savedProfile = nil; verification = nil; rightVerification = nil   // like a re-fit: save again to keep it
            Task { await refreshPhaseCorrection() }
        }
    }
    private var phaseStatus: PhaseCorrectionStatus?
    /// The phase correction that will be saved with the profile, or why there is none (nil while it is off or
    /// before the fit).
    public var phaseCorrectionStatus: PhaseCorrectionStatus? { phaseCorrectionEnabled && fit != nil ? phaseStatus : nil }

    // MARK: Subwoofer (SB10) — state; behaviour in MeasurementWizardModel+Subwoofer.swift
    /// Output channel of a subwoofer to set up with the main speakers (nil = none: the Subwoofer step is skipped).
    public var subwooferChannel: Int? {
        didSet {
            guard subwooferChannel != oldValue else { return }
            if subwooferChannel != nil { subwooferOnMainOutputs = false }
            invalidateLevel(); clearSubwoofer()
        }
    }
    /// Crossover between the main speakers and the subwoofer, Hz (clamped to `Crossover.frequencyRange`).
    public var crossoverFrequency: Double = Crossover.defaultFrequency {
        didSet {
            let f = Crossover(frequency: crossoverFrequency).frequency
            if f != crossoverFrequency { crossoverFrequency = f; return }
            if crossoverFrequency != oldValue { subwooferSettingsChanged() }
        }
    }
    public var crossoverSlope: Crossover.Slope = .lr4 { didSet { if crossoverSlope != oldValue { subwooferSettingsChanged() } } }
    /// High-pass the main speakers at the crossover (off: full-range mains, the sub fills in below).
    public var highPassMains = true { didSet { if highPassMains != oldValue { subwooferSettingsChanged() } } }
    /// Also fit an EQ for the subwoofer's own response below the crossover.
    public var subwooferEQEnabled = true { didSet { if subwooferEQEnabled != oldValue { subwooferSettingsChanged() } } }
    /// The sweep of the subwoofer alone, at the reference spot.
    public internal(set) var subwooferMeasurement: PositionMeasurement?
    /// Level, delay, polarity and EQ worked out from `subwooferMeasurement` and the main speakers' measurement and
    /// fit; saved with the profile when present.
    public internal(set) var subwooferSetup: WizardSubwooferSetup?
    /// Why the last subwoofer measurement can't be used (nil = fine, or nothing measured).
    public internal(set) var subwooferProblem: String?
    @ObservationIgnored var subwooferGeneration = 0
    /// The newest refresh of `subwooferSetup` while it runs (nil = `subwooferSetup` is up to date).
    var subwooferRefresh: Task<Void, Never>?
    /// The computation behind `subwooferSetup` (tests hold it back to control when it finishes).
    @ObservationIgnored var subwooferCompute: @Sendable (WizardSubwoofer.Input) async -> WizardSubwoofer.Outcome = { WizardSubwoofer.compute($0) }

    // MARK: Subwoofer on the main outputs (SB11) — state; behaviour in MeasurementWizardModel+SubwooferHardware.swift
    /// The subwoofer plays from the main speakers' outputs through its own crossover: a "Sub setup" step advises where
    /// to set its low-pass, volume and phase switch before the usual measurement.
    public var subwooferOnMainOutputs = false {
        didSet {
            guard subwooferOnMainOutputs != oldValue else { return }
            if subwooferOnMainOutputs { subwooferChannel = nil }
            invalidateLevel(); clearHardwareSubwoofer()
        }
    }
    /// Slope of the subwoofer's own low-pass: `.bw2` (12 dB/oct) or `.lr4` (24 dB/oct).
    public var subwooferLowPassSlope: Crossover.Slope = .lr4 { didSet { if subwooferLowPassSlope != oldValue { refreshHardwareAdvice() } } }
    /// The main speakers alone, the subwoofer alone (low-pass open) and both together after setting the controls.
    public internal(set) var hardwareMains: PositionMeasurement?
    public internal(set) var hardwareSubwoofer: PositionMeasurement?
    public internal(set) var hardwareAdvice: SubwooferHardwareAdvisor.Advice?
    public internal(set) var hardwareCheck: WizardHardwareCheck?
    /// Why the last sweep of the Sub setup step can't be used (nil = fine).
    public internal(set) var hardwareProblem: String?

    // MARK: Save
    public var profileName = ""
    public var profileKind: Profile.Kind = .speakers
    public var assignToOutput = true
    public var assignToDataSourceOnly = true
    public internal(set) var savedProfile: Profile?

    /// `Profile.unknownFields` key holding the measurement's `QualityReport`.
    public static let qualityFieldKey = "measurementQuality"

    // MARK: Verify
    public var verificationToleranceDB: Double = 3
    public private(set) var verification: VerificationOutcome?
    /// Right speaker's verification (left/right mode).
    public private(set) var rightVerification: VerificationOutcome?

    public init(app: AppModel) {
        self.app = app
        sweepDuration = app.settings.settings.sweepDuration
        sweepRepeats = min(max(app.settings.settings.sweepRepeats, WizardAnalysis.sweepRepeatRange.lowerBound), WizardAnalysis.sweepRepeatRange.upperBound)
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
        if let d = outputDevice {
            outputChannels = outputChannels.filter { $0 < d.outputChannels }
            if leftSpeakerChannel >= d.outputChannels { leftSpeakerChannel = 0 }
            if rightSpeakerChannel >= d.outputChannels { rightSpeakerChannel = min(1, max(d.outputChannels - 1, 0)) }
            if let l = loopbackOutputChannel, l >= d.outputChannels { loopbackOutputChannel = nil }
            if let s = subwooferChannel, s >= d.outputChannels { subwooferChannel = nil }
        }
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
        micCalInverted = micCalID.map { app.settings.settings.invertedMicCalibrations.contains($0) } ?? false
        guard let uid = inputUID else { return }
        app.settings.update { $0.micCalibrationByInputUID[uid] = micCalID }
    }

    private func rememberInversion() {
        guard let id = micCalID else { return }
        let on = micCalInverted
        app.settings.update { s in
            s.invertedMicCalibrations.removeAll { $0 == id }
            if on { s.invertedMicCalibrations.append(id) }
        }
    }

    /// Re-reads the calibration remembered for the current input (after the mic-calibration flow assigned one, T26).
    public func reloadMicCalAssignment() {
        guard let uid = inputUID, let id = app.settings.settings.micCalibrationByInputUID[uid],
              app.micCals.entry(id: id) != nil, id != micCalID else { return }
        micCalID = id
    }

    /// The selected calibration with the invert option applied.
    public var effectiveMicCalibration: MicCalibration? {
        app.micCals.entry(id: micCalID)?.calibration.withInversion(micCalInverted)
    }

    // MARK: Channels and timing

    public var isLeftRight: Bool { calibrationMode == .leftRight }

    /// Output channels of each sweep pass at one position: the ticked channels, or left (+ loopback output)
    /// then right (+ loopback output). With a subwoofer (SB10) the loopback output also plays with the ticked channels,
    /// so the main speakers and the sub share one timing reference.
    public var sweepPasses: [[Int]] {
        let lb = loopbackOutputChannel.map { [$0] } ?? []
        guard isLeftRight else { return [Array(Set(outputChannels).union(hasSubwoofer || hasSharedSubwoofer ? lb : [])).sorted()] }
        return [Array(Set([leftSpeakerChannel] + lb)).sorted(), Array(Set([rightSpeakerChannel] + lb)).sorted()]
    }

    /// Channels the level-check burst plays on. Left/right mode plays both speakers at once (+ loopback output),
    /// which reads at least as hot as either speaker alone, so the chosen level is safe for each single-speaker sweep.
    public var levelCheckChannels: [Int] { Array(Set(sweepPasses.flatMap { $0 })).sorted() }

    /// Estimated playback time of all sweeps still to come for a full measurement (positions × passes), seconds.
    public var estimatedTotalSeconds: Double {
        Double(positions * sweepPasses.count)
            * WizardAnalysis.passSeconds(duration: sweepDuration, repeats: sweepRepeats, sampleRate: outputDevice?.sampleRate ?? 48_000)
    }

    /// "≈ 1 min 10 s of sweeps (2 positions × left + right, 6 s × 3)".
    public var estimatedTimeText: String {
        if isMovingMic {   // T38
            let t = Int(movingMicPlannedSeconds.rounded())
            return "≈ \(t) s of pink noise (moving mic" + (isLeftRight ? ", left and right alternating)" : ")")
        }
        let t = Int(estimatedTotalSeconds.rounded())
        let time = t >= 60 ? "\(t / 60) min \(t % 60) s" : "\(t) s"
        let what = (positions > 1 ? "\(positions) positions × " : "") + (isLeftRight ? "left + right, " : "")
            + SweepSettings(duration: sweepDuration, repeats: sweepRepeats).label + (sweepRepeats > 1 ? "" : " sweep")
        return "≈ \(time) of playback (\(what))"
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
        if isLeftRight {
            for (label, c) in [("Left speaker", leftSpeakerChannel), ("Right speaker", rightSpeakerChannel)] + (loopbackOutputChannel.map { [("Loopback output", $0)] } ?? [])
            where c >= o.outputChannels || c < 0 {
                out.append(.channelOutOfRange("\(label) channel \(c + 1) doesn't exist on \(o.name)."))
            }
            if leftSpeakerChannel == rightSpeakerChannel {
                out.append(.channelOutOfRange("The left and right speakers must be on different output channels."))
            }
            if let l = loopbackOutputChannel, l == leftSpeakerChannel || l == rightSpeakerChannel {
                out.append(.channelOutOfRange("The loopback output must differ from the speaker channels."))
            }
        } else {
            if outputChannels.isEmpty { out.append(.noOutputChannels) }
            if let bad = outputChannels.first(where: { $0 >= o.outputChannels }) {
                out.append(.channelOutOfRange("Output channel \(bad + 1) doesn't exist on \(o.name)."))
            }
        }
        out += subwooferSetupProblems(output: o)   // SB10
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
        case .subwooferSetup: guard hasSharedSubwoofer, canStartMeasuring else { return refuse(levelRefusal ?? .levelNotChecked) }
        case .measure: guard canStartMeasuring else { return refuse(levelRefusal ?? .levelNotChecked) }
        case .result: guard outcome != nil, !takes.isEmpty else { return }
        case .fit: guard measurementsUsable else { return refuse(.measurementUnusable(unusableReason)) }
        case .subwoofer: guard hasSubwoofer, fit != nil else { return refuse(.noFit) }
        case .save, .verify: guard fit != nil else { return refuse(.noFit) }
        }
        error = nil
        if s != .levelCheck { stopLiveMeter() }
        step = s
        // The fit step's options (arrival alignment) may have changed since the sub was measured.
        if s == .subwoofer, subwooferMeasurement != nil { startSubwooferRefresh() }
    }

    /// The steps of this run, in order: the Subwoofer step only with a subwoofer on its own output, the Sub setup
    /// step only with one on the main speakers' outputs.
    public var steps: [Step] {
        Step.allCases.filter { ($0 != .subwoofer || hasSubwoofer) && ($0 != .subwooferSetup || hasSharedSubwoofer) }
    }

    public func back() {
        guard !busy else { return }
        let order = steps
        guard let prev = order.firstIndex(of: step).map({ $0 > 0 ? order[$0 - 1] : nil }) ?? Step(rawValue: step.rawValue - 1) else { return }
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

    /// The current level step, dB (1 with `fineLevelSteps`, else 3).
    public var levelStepDB: Double { fineLevelSteps ? AudioSafety.fineLevelStep : AudioSafety.levelStep }
    public func raiseLevel() { levelDBFS = AudioSafety.raisedLevel(levelDBFS, ceiling: ceilingDBFS, step: levelStepDB); lastReading = nil }
    public func lowerLevel() { levelDBFS = AudioSafety.loweredLevel(levelDBFS, step: levelStepDB); lastReading = nil }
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
    func makeRequest(tail: Double = 0.5, outputChannels channels: [Int]? = nil) throws -> (PlayRecordRequest, DeviceSummary) {
        if let p = setupProblems.first { throw p }
        guard let o = outputDevice, let i = inputDevice else { throw WizardRefusal.noOutputSelected }
        let ceiling = AudioSafety.sessionCeiling(level: levelDBFS, ceiling: ceilingDBFS)
        guard ceiling <= AudioSafety.hardMaxDBFS else { throw WizardRefusal.levelAboveHardMaximum }
        let inputs = [inputChannel] + (loopbackChannel.map { [$0] } ?? [])
        let req = PlayRecordRequest(outputUID: o.uid, outputChannels: channels ?? levelCheckChannels, inputUID: i.uid,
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

    /// The spots on the position map for the current count (centre first).
    public var spots: [MeasurementSpot] { MeasurementSpotLayout.spots(count: positions) }
    /// The next spot to measure: the first that is neither measured nor dropped (nil = all done).
    public var nextSpot: Int? {
        let measured = Set(takes.map(\.spot))
        return (1...max(positions, 1)).first { !measured.contains($0) && !droppedSpots.contains($0) }
    }
    /// The next spot's number (`positions + 1` when all are done).
    public var nextPosition: Int { nextSpot ?? positions + 1 }
    public var allPositionsDone: Bool { nextSpot == nil }
    /// "Centre only" quick mode: one position, and the wizard moves straight on to the result.
    public var isCentreOnly: Bool { positions == 1 }

    /// The take of `spot`, if measured.
    public func take(spot: Int) -> PositionTake? { takes.first { $0.spot == spot } }

    /// State of a spot on the map.
    public func spotState(_ spot: Int) -> SpotState {
        if take(spot: spot) != nil { return consistency(spot: spot).contains { $0.trebleFlagged } ? .flagged : .measured }
        if droppedSpots.contains(spot) { return .dropped }
        return spot == nextSpot ? .next : .pending
    }

    /// The map's label for a spot: "Position 2 (left)".
    public func spotLabel(_ spot: Int) -> String {
        let name = MeasurementSpotLayout.spots(count: MeasurementSpotLayout.maxCount).first { $0.number == spot }?.name
        return "Position \(spot)" + (name.map { " (\($0))" } ?? "")
    }

    /// Where to put the mic for `spot`, in words ("40 cm to the left of the centre spot").
    public func spotInstruction(_ spot: Int) -> String {
        guard let s = MeasurementSpotLayout.spots(count: MeasurementSpotLayout.maxCount).first(where: { $0.number == spot }) else { return "" }
        if s.x == 0 && s.y == 0 { return "Put the mic at the centre of the listening position, where your head is." }
        func cm(_ v: Double) -> String { "\(Int(abs(v).rounded())) cm" }
        var parts: [String] = []
        if s.y != 0 { parts.append(s.y > 0 ? "\(cm(s.y)) forward (towards the speakers)" : "\(cm(s.y)) back") }
        if s.x != 0 { parts.append(s.x < 0 ? "\(cm(s.x)) to the left" : "\(cm(s.x)) to the right") }
        return "Move the mic " + parts.joined(separator: " and ") + " of the centre spot."
    }

    /// The user can leave the Measure step for the result (at least one position measured, nothing running).
    public var canContinueToResult: Bool { !busy && !takes.isEmpty && outcome != nil }

    /// Explicit user action: continue to the result with the positions measured so far.
    public func continueToResult() { goTo(.result) }

    /// Mic-angle reminder matching the selected calibration file's orientation (0° / 90°) where it is known.
    public var micAimHint: String {
        let toward = isLeftRight ? "at the point midway between the speakers" : "at the speaker(s)"
        guard let cal = app.micCals.entry(id: micCalID)?.calibration else {
            return "No calibration file: point the mic \(toward), the same way at every spot."
        }
        switch cal.orientation {
        case .ninetyDegrees?:
            return "90° calibration: point the mic straight up at the ceiling at every spot (don't aim it at the speakers)."
        case .onAxis?:
            return "0° calibration: point the mic \(toward) at every spot, level with the tweeters."
        case nil:
            return "The calibration file doesn't say 0° or 90°: point the mic the same way at every spot — straight up for a 90° file, \(toward) for a 0° file."
        }
    }

    /// Ear-height reminder shown with the map.
    public static let earHeightHint = "Mic capsule at ear height where your head is (seated: usually 1.1–1.2 m), on a stand, not hand-held."

    /// Per-position consistency of `spot` against the other measured positions (T34): one entry per speaker
    /// (left/right mode: left then right). Empty with fewer than two positions.
    public func consistency(spot: Int) -> [PositionConsistency] {
        guard let i = takes.firstIndex(where: { $0.spot == spot }) else { return [] }
        var out: [PositionConsistency] = []
        if let c = WizardAnalysis.consistency(takes.map(\.left), usableRange: outcome?.usableRange), i < c.count { out.append(c[i]) }
        if isLeftRight, takes.allSatisfy({ $0.right != nil }),
           let c = WizardAnalysis.consistency(takes.compactMap(\.right), usableRange: rightOutcome?.usableRange), i < c.count {
            out.append(c[i])
        }
        return out
    }

    /// Plain-language consistency notes for `spot` (nil when it agrees with the others or is the only position).
    public func consistencyNotes(spot: Int) -> [String] {
        let checks = consistency(spot: spot)
        return checks.enumerated().compactMap { k, c in
            let speaker = isLeftRight ? (k == 0 ? "Left speaker: " : "Right speaker: ") : ""
            return WizardAnalysis.consistencyText(c, spot: spot).map { speaker + $0 }
        }
    }

    private func positionsChanged(from old: Int) {
        let clamped = min(max(positions, 1), MeasurementSpotLayout.maxCount)
        if clamped != positions { positions = clamped; return }
        guard positions != old else { return }
        let before = takes.count
        takes.removeAll { $0.spot > positions }
        droppedSpots = droppedSpots.filter { $0 <= positions }
        if takes.count != before { takesChanged() }
    }

    /// Both (or, in together mode, the one) combined measurements can be fitted.
    public var measurementsUsable: Bool {
        guard outcome?.isUsable == true else { return false }
        return !isLeftRight || rightOutcome?.isUsable == true
    }

    private var unusableReason: String {
        if let r = outcome?.refusalReason { return isLeftRight ? "left speaker: \(r)" : r }
        if isLeftRight, let r = rightOutcome?.refusalReason { return "right speaker: \(r)" }
        return "no measurement"
    }

    private func passLabel(_ pass: Int) -> String {
        isLeftRight ? (pass == 0 ? "left speaker" : "right speaker") : ""
    }

    /// Explicit user action: sweep the next microphone position (left/right mode: the left speaker, then the
    /// right). Every finished position updates the running average (`outcome`). In "centre only" mode (one
    /// position) the wizard then moves straight to `.result`; with several positions it stays on `.measure`, so any
    /// position can be redone or dropped before `continueToResult()`.
    public func measureNextPosition() async {
        if measureMethod == .movingMic { return await startMovingMic() }   // T38: one capture instead of spots
        guard let spot = nextSpot else { return }
        await measure(spot: spot)
    }

    /// Explicit user action: measure `spot` again, replacing its take (or bringing a dropped spot back).
    public func redoPosition(_ spot: Int) async {
        guard (1...positions).contains(spot) else { return }
        await measure(spot: spot)
    }

    /// Drops `spot`'s take (if any) and skips that spot; the average is recomputed from the rest.
    public func dropPosition(_ spot: Int) {
        guard !busy, (1...positions).contains(spot) else { return }
        takes.removeAll { $0.spot == spot }
        droppedSpots.insert(spot)
        takesChanged()
    }

    private func measure(spot: Int) async {
        guard !busy else { return }
        guard canStartMeasuring else { return refuse(levelRefusal ?? setupProblems.first ?? .levelNotChecked) }
        // A (re)measurement always happens on the Measure step: it replaces the average a later step was built on.
        if step != .measure { step = .measure }
        do {
            let passes = sweepPasses
            let requests = try passes.map { try makeRequest(tail: 0.5, outputChannels: $0) }
            try await ensureMicrophone()
            stopLiveMeter()
            guard let o = outputDevice else { throw WizardRefusal.noOutputSelected }
            let sweep = LogSweep(config: WizardAnalysis.sweepConfig(sampleRate: o.sampleRate, levelDBFS: levelDBFS,
                                                                    duration: sweepDuration, repeats: sweepRepeats))
            busy = true
            defer { busy = false; statusText = nil; progress = 0 }
            let micCal = effectiveMicCalibration
            var measured: [PositionMeasurement] = []
            for (k, (req, _)) in requests.enumerated() {
                let where_ = positions > 1 ? "position \(spot) of \(positions)" : ""
                let what = [where_, passLabel(k)].filter { !$0.isEmpty }.joined(separator: " — ")
                statusText = what.isEmpty ? "Measuring…" : "Measuring \(what)…"
                let seconds = Double(sweep.playback.count) / o.sampleRate + req.tailSeconds
                let ticker = startProgress(seconds: seconds)
                defer { ticker.cancel() }
                let take = try await audio.playRecord(req, signal: sweep.playback)
                measured.append(try await Task.detached(priority: .userInitiated) {
                    try WizardAnalysis.analyze(take: take, sweep: sweep, micCal: micCal)
                }.value)
            }
            // Store only after every pass of this position succeeded, so left and right stay paired.
            let take = PositionTake(spot: spot, left: measured[0], right: isLeftRight && measured.count > 1 ? measured[1] : nil,
                                    sampleRate: o.sampleRate)
            takes.removeAll { $0.spot == spot }
            takes.append(take)
            takes.sort { $0.spot < $1.spot }
            droppedSpots.remove(spot)
            app.settings.update {
                $0.lastMeasurementOutputUID = o.uid
                $0.lastMeasurementInputUID = self.inputUID
                $0.sweepDuration = self.sweepDuration
                $0.sweepRepeats = self.sweepRepeats
            }
            takesChanged()
            error = nil
            if isCentreOnly && allPositionsDone && outcome != nil { step = .result }
        } catch {
            self.error = ErrorMapper.map(error, context: "Measurement")
        }
    }

    /// Recomputes the running average(s) from `takes` and invalidates anything derived from the old average.
    private func takesChanged() {
        let settings = SweepSettings(duration: sweepDuration, repeats: sweepRepeats)
        let rate = takes.first?.sampleRate ?? outputDevice?.sampleRate ?? 48_000
        // T38: a moving-mic capture is one take; its outcomes carry the capture summary instead of sweep settings.
        let moving = measureMethod == .movingMic ? movingMicSummaries : nil
        outcome = try? WizardAnalysis.combine(completed, sampleRate: rate)
        if let moving { outcome?.movingMic = moving.first } else { outcome?.sweep = settings }
        let right = completedRight
        if isLeftRight, !right.isEmpty, right.count == takes.count {
            rightOutcome = try? WizardAnalysis.combine(right, sampleRate: rate)
            if let moving { rightOutcome?.movingMic = moving.count > 1 ? moving[1] : nil } else { rightOutcome?.sweep = settings }
        } else {
            rightOutcome = nil
        }
        fit = nil; stereoFit = nil; savedProfile = nil; verification = nil; rightVerification = nil
        clearSubwoofer()   // SB10: measured against the old positions
    }

    /// Discards the measurements and returns to the level step.
    public func measureAgain() {
        guard !busy else { return }
        takes = []; droppedSpots = []; outcome = nil; rightOutcome = nil
        movingMicResults = []; movingMicLive = []; movingMicElapsed = 0   // T38
        fit = nil; stereoFit = nil; savedProfile = nil; verification = nil; rightVerification = nil
        clearSubwoofer()
        step = .levelCheck
        lastReading = nil
    }

    // MARK: Moving mic (T38)

    /// Noise captured per speaker in the finished capture, seconds.
    @ObservationIgnored private var movingMicCapturedSeconds: [Double] = []

    public var isMovingMic: Bool { measureMethod == .movingMic }

    /// The capture plan for the current device, level and length.
    public var movingMicPlan: MovingMicPlan? {
        guard let o = outputDevice else { return nil }
        return MovingMicPlan(sampleRate: o.sampleRate, levelDBFS: levelDBFS, seconds: movingMicSeconds)
    }

    /// Planned noise playback for a full capture (all speakers), seconds, plus the pre-roll.
    public var movingMicPlannedSeconds: Double {
        guard let p = movingMicPlan else { return 0 }
        return MovingMicPlan.preRollSeconds + p.secondsPerPass * Double(sweepPasses.count)
    }

    /// 0…1 while capturing (1 when finished).
    public var movingMicProgress: Double {
        if !movingMicRunning { return movingMicResults.isEmpty ? 0 : 1 }
        return movingMicTotal > 0 ? min(1, movingMicElapsed / movingMicTotal) : 0
    }

    /// Seconds left in the running capture (0 when idle).
    public var movingMicRemainingSeconds: Double { movingMicRunning ? max(0, movingMicTotal - movingMicElapsed) : 0 }

    /// The summaries of the finished capture (one per speaker), used by the outcomes.
    var movingMicSummaries: [MovingMicSummary] {
        movingMicResults.enumerated().map { i, r in
            MovingMicSummary(seconds: i < movingMicCapturedSeconds.count ? movingMicCapturedSeconds[i] : r.analysedSeconds,
                             frames: r.frameCount, reference: r.reference)
        }
    }

    /// Plain-language instructions for the moving-mic capture.
    public var movingMicInstruction: String {
        let who = isLeftRight ? "The left and right speakers take turns (about a second each) while you keep moving. " : ""
        return "Press Start, then move the mic slowly and steadily — about the speed of a slow walk, 10–20 cm per second — "
            + "through the space your head occupies when listening: side to side, forward and back and a little up and down, "
            + "within about 50 cm of the centre. Keep the capsule at ear height and pointing the same way throughout. "
            + who + "Pink noise plays for about \(Int(movingMicPlannedSeconds.rounded())) s."
    }

    private func methodChanged() {
        guard !busy else { return }
        takes = []; droppedSpots = []
        movingMicResults = []; movingMicLive = []; movingMicElapsed = 0; movingMicCapturedSeconds = []
        takesChanged()
        if step > .measure { step = .measure }
    }

    /// Explicit user action: play continuous pink noise at the checked level and record while the user moves the mic
    /// (left/right mode: the speakers alternate segment by segment, so both are averaged over the same path). The
    /// capture is cut into ≈ 1.2 s play+record segments, each through the same guarded request as a sweep
    /// (`makeRequest`: level ceiling, physical-output confirmation, setup checks); the live averaged spectrum updates
    /// after each. A 1.5 s silent pre-roll measures the background noise first. Replaces any previous measurement.
    public func startMovingMic() async {
        guard !busy else { return }
        guard canStartMeasuring else { return refuse(levelRefusal ?? setupProblems.first ?? .levelNotChecked) }
        if step != .measure { step = .measure }
        do {
            let passes = sweepPasses
            let requests = try passes.map { try makeRequest(tail: 0, outputChannels: $0).0 }
            try await ensureMicrophone()
            stopLiveMeter()
            guard let o = outputDevice, let plan = movingMicPlan else { throw WizardRefusal.noOutputSelected }
            // A new capture replaces the old measurement.
            takes = []; droppedSpots = []; movingMicResults = []; movingMicCapturedSeconds = []
            takesChanged()
            busy = true; movingMicRunning = true; movingMicStopRequested = false
            movingMicElapsed = 0
            movingMicTotal = MovingMicPlan.preRollSeconds + plan.secondsPerPass * Double(passes.count)
            movingMicLive = []
            defer { busy = false; movingMicRunning = false; statusText = nil; progress = 0 }
            let micCal = effectiveMicCalibration
            var averagers = passes.map { _ in MovingMicAverager(noise: plan.noise, config: plan.config) }
            var offsets = passes.map { _ in 0 }
            var segmentsDone = passes.map { _ in 0 }
            var clean = true
            var appliedGain = 0.0

            func timed(_ seconds: Double, _ body: () async throws -> RecordedTake) async throws -> RecordedTake {
                let base = movingMicElapsed, start = Date()
                let ticker = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 100_000_000)
                        guard let self else { return }
                        self.movingMicElapsed = base + min(seconds, Date().timeIntervalSince(start))
                        self.progress = self.movingMicProgress
                    }
                }
                defer { ticker.cancel() }
                let t = try await body()
                movingMicElapsed = base + seconds
                progress = movingMicProgress
                return t
            }

            statusText = "Listening to the background noise — keep quiet…"
            let silence = [Float](repeating: 0, count: plan.preRollSamples)
            let pre = try await timed(MovingMicPlan.preRollSeconds) { try await audio.playRecord(requests[0], signal: silence) }
            guard let preMic = pre.recording.first else { throw MeasurementError.emptyInput }
            for i in averagers.indices { averagers[i].addBackground(preMic) }
            clean = clean && pre.isClean

            var segment = 0
            while !movingMicStopRequested {
                let k = segment % passes.count
                segment += 1
                guard segmentsDone[k] < plan.segmentsPerPass else {
                    if segmentsDone.allSatisfy({ $0 >= plan.segmentsPerPass }) { break }
                    continue
                }
                statusText = "Move the mic slowly around the listening area" + (isLeftRight ? " (\(passLabel(k)))…" : "…")
                let signal = plan.noise.samples(count: plan.segmentSamples, startingAt: offsets[k])
                let take = try await timed(plan.segmentSeconds) { try await audio.playRecord(requests[k], signal: signal) }
                guard let mic = take.recording.first else { throw MeasurementError.emptyInput }
                let loop = take.recording.count > 1 ? take.recording[1] : nil
                let before = averagers[k]
                averagers[k] = await Task.detached(priority: .userInitiated) {
                    var a = before
                    a.addSegment(mic: mic, loopback: loop)
                    return a
                }.value
                offsets[k] += plan.segmentSamples
                segmentsDone[k] += 1
                clean = clean && take.isClean
                appliedGain = min(appliedGain, take.appliedGainDB)
                // Live display: each speaker's running average, mic-calibrated.
                movingMicLive = averagers.compactMap { a in a.currentResponse().map { r in micCal.map { $0.apply(to: r) } ?? r } }
            }
            let finished = averagers
            let results = try await Task.detached(priority: .userInitiated) { try finished.map { try $0.result() } }.value
            let ms = results.map {
                WizardAnalysis.movingMicMeasurement($0, micCal: micCal, appliedGainDB: appliedGain, cleanIO: clean)
            }
            movingMicResults = results
            movingMicCapturedSeconds = segmentsDone.map { Double($0) * plan.segmentSeconds }
            takes = [PositionTake(spot: 1, left: ms[0], right: isLeftRight && ms.count > 1 ? ms[1] : nil, sampleRate: o.sampleRate)]
            app.settings.update {
                $0.lastMeasurementOutputUID = o.uid
                $0.lastMeasurementInputUID = self.inputUID
            }
            takesChanged()
            error = nil
        } catch MovingMicError.notEnoughSignal {
            movingMicLive = []
            error = ErrorMapper.map(WizardRefusal.measurementUnusable("the capture was stopped before enough noise was recorded. Press Start and let it run."))
        } catch {
            self.error = ErrorMapper.map(error, context: "Moving-mic measurement")
        }
    }

    /// Explicit user action: stop the running capture after the current segment (≈ 1 s). Whatever was captured is
    /// averaged if it is enough; otherwise nothing is kept.
    public func stopMovingMic() {
        guard movingMicRunning else { return }
        movingMicStopRequested = true
        statusText = "Stopping…"
    }

    /// Explicit user action: discard the moving-mic result and capture again.
    public func redoMovingMic() async {
        guard !busy else { return }
        await startMovingMic()
    }

    /// The Measure step's live (or final) moving-mic plot: each speaker's average and the target.
    public var movingMicPlot: PlotModel? {
        let labels = isLeftRight ? ["Left speaker", "Right speaker"] : [movingMicRunning ? "Average so far" : "Moving-mic average"]
        let finished = movingMicRunning ? nil : [outcome, rightOutcome].compactMap { $0?.response }
        let curves = (finished?.isEmpty == false ? finished! : movingMicLive)
        let live = curves.enumerated().map { (label: $0.offset < labels.count ? labels[$0.offset] : "Speaker \($0.offset + 1)", response: $0.element) }
        return WizardAnalysis.movingMicPlot(live: live, target: effectiveTarget,
                                            usableRange: movingMicRunning ? nil : usableRangeForFit)
    }

    // MARK: Suggested settings

    /// The analyser's recommendation for a marginal measurement, as offered sweep settings (nil = none needed).
    public var suggestedSweep: (settings: SweepSettings, reaches: Bool, bands: [Double])? {
        let outs = [outcome, rightOutcome].compactMap { $0 }
        guard let o = outs.first else { return nil }
        let measured = o.sweep ?? SweepSettings(duration: sweepDuration, repeats: sweepRepeats)
        return WizardAnalysis.suggestedSettings(for: outs, measuredWith: measured)
    }

    /// One-click "use suggested settings": adopts the suggested length/repeats and starts over at the level
    /// step (the level and ceiling are unchanged; nothing plays until the user clicks again).
    public func applySuggestedSettings() {
        guard !busy, let s = suggestedSweep?.settings else { return }
        sweepDuration = s.duration
        sweepRepeats = s.repeats
        app.settings.update { $0.sweepDuration = s.duration; $0.sweepRepeats = s.repeats }
        measureAgain()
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

    /// The trustworthy range the fit may use (left/right: both channels' intersection).
    public var usableRangeForFit: ClosedRange<Double>? {
        guard let o = outcome else { return nil }
        guard isLeftRight else { return o.usableRange }
        guard let a = o.usableRange, let b = rightOutcome?.usableRange else { return nil }
        let lo = max(a.lowerBound, b.lowerBound), hi = min(a.upperBound, b.upperBound)
        return hi > lo ? lo...hi : nil
    }

    /// The configuration the fit will use (band clamped to the usable range by default).
    public var fitConfig: FitConfig? {
        guard let o = outcome else { return nil }
        return WizardAnalysis.fitConfig(preset: preset, maxFilters: maxFilters, maxBoostDB: maxBoostDB,
                                        sampleRate: o.sampleRate, usableRange: usableRangeForFit,
                                        clampToUsable: limitToUsableRange, allowTilt: allowTilt)
    }

    public func runFit() async {
        guard !busy else { return }
        guard measurementsUsable, let o = outcome else { return refuse(.measurementUnusable(unusableReason)) }
        guard let target = effectiveTarget, let cfg = fitConfig else { return }
        busy = true; statusText = "Fitting…"
        defer { busy = false; statusText = nil }
        let measurement = o.response
        let right = isLeftRight ? rightOutcome?.response : nil
        let settings = CalibrationFit.Settings(mode: right == nil ? .single : (stereoFitMode == .linked ? .linked : .separate),
                                               config: cfg)
        // T48: a target's "limit correction to" range narrows the band this fit runs on; the profile's recipe keeps the
        // unlimited `settings`, and a retarget applies the limit of whichever target it fits to (as here).
        let limited: CalibrationFit.Settings
        do { limited = try ProfileRetargeting.settings(settings, limitedTo: target.correctionLimit) } catch {
            self.error = ErrorMapper.map(error, context: "Fit")
            return
        }
        // The same function a profile's retarget runs (T28), so a refit of the saved measurement equals this fit.
        let outcome = await Task.detached(priority: .userInitiated) {
            try? CalibrationFit.run(limited, left: measurement, right: right, target: { target.response(on: $0) })
        }.value
        guard let outcome else { return }
        stereoFit = outcome.stereo
        fit = outcome.left
        fitSettings = settings
        fitUsableRange = usableRangeForFit
        fitTarget = target
        savedProfile = nil; verification = nil; rightVerification = nil
        if profileName.isEmpty || profileName.hasSuffix(" (measured)") {
            profileName = "\(outputDevice?.name ?? "Speakers") (measured)"
        }
        await refreshPhaseCorrection()
        await refreshSubwoofer()   // SB10: the sub is aligned to the corrected mains
        if step < .fit { step = .fit }
    }

    /// T83: fits (or clears) the phase correction for the current measurement. Runs after every fit and when the
    /// option is switched.
    public func refreshPhaseCorrection() async {
        guard phaseCorrectionEnabled, let o = outcome else { phaseStatus = nil; return }
        let right = isLeftRight ? rightOutcome : nil
        let status = await Task.detached(priority: .userInitiated) { WizardPhaseFit.fit(left: o, right: right) }.value
        guard phaseCorrectionEnabled else { phaseStatus = nil; return }
        phaseStatus = status
    }

    /// Plain-language summary of the left/right level match (nil outside left/right mode or before the fit).
    public var levelMatchSummary: String? {
        guard let r = stereoFit else { return nil }
        let measured = Fmt.db(r.measuredLevelDifferenceDB)
        let louder = r.correctedLevelDifferenceDB >= 0 ? "left" : "right"
        let trim = max(r.leftTrimDB, r.rightTrimDB)
        return "Left − right level, \(Fmt.range(r.levelMatchBandMin...r.levelMatchBandMax)): \(measured) measured. "
            + (trim < 0.05 ? "Already matched." : "The \(louder) channel is turned down \(Fmt.db(trim, unit: " dB").replacingOccurrences(of: "+", with: "")) to match.")
    }

    // MARK: Save

    /// Saves the fitted profile (with measurement + target snapshots) and assigns it to the measured output.
    public func saveProfile() {
        guard let fit, let o = outcome, let target = fitTarget else { return refuse(.noFit) }
        // The sub's delay and EQ would be the old crossover's, saved with the new one.
        guard !isRefreshingSubwoofer else { return refuse(.busy) }
        let targetResponse = target.response(on: o.response.frequencies)
        var positionsText = o.positions.count > 1 ? "\(o.positions.count)-position average" : "Listening position"
        // T38: the snapshot records how it was measured.
        let method: MeasurementMethod = o.movingMic != nil ? .movingMic : .sweep
        if let m = o.movingMic { positionsText = "Moving-mic average (\(Int(m.seconds.rounded())) s)" }
        var notes: String
        var profile: Profile
        if let st = stereoFit, let r = rightOutcome {
            let snapL = MeasurementSnapshot(label: "Left speaker, \(positionsText.lowercased())", date: app.environment.now(),
                                            channel: .left, raw: o.response, predictedCorrected: st.left.predicted,
                                            positions: positionSnapshots(right: false), method: method)
            let snapR = MeasurementSnapshot(label: "Right speaker, \(positionsText.lowercased())", date: app.environment.now(),
                                            channel: .right, raw: r.response, predictedCorrected: st.right.predicted,
                                            positions: positionSnapshots(right: true), method: method)
            notes = "Fitted to \(target.displayName) over \(Fmt.range(fit.band)), "
                + (st.mode == .linked ? "one linked correction from the left/right average" : "separate left/right corrections")
                + "; L−R level \(Fmt.db(st.measuredLevelDifferenceDB, decimals: 2)) measured, trims L \(Fmt.db(st.leftTrimDB, decimals: 2)) / R \(Fmt.db(st.rightTrimDB, decimals: 2))."
            profile = Profile(name: profileName.isEmpty ? "Measured profile" : profileName, kind: profileKind,
                              targetID: target.id, targetCurve: targetResponse, measurements: [snapL, snapR],
                              notes: notes, source: .measured)
            profile.stereoEQ = StereoEQ(left: EQSettings(preampDB: st.leftPreampDB, filters: st.left.filters),
                                        right: EQSettings(preampDB: st.rightPreampDB, filters: st.right.filters))
            if let s = fitSettings {
                profile.fitRecipe = ProfileRetargeting.recipe(settings: s, preset: preset.rawValue, usableRange: fitUsableRange,
                                                              measurementIDs: [snapL.id, snapR.id])
            }
        } else {
            let snapshot = MeasurementSnapshot(label: positionsText, date: app.environment.now(), raw: o.response,
                                               predictedCorrected: fit.predicted, positions: positionSnapshots(right: false),
                                               method: method)
            notes = "Fitted to \(target.displayName) over \(Fmt.range(fit.band)); RMS error in the correctable band \(Fmt.db(fit.correctableBeforeStats.rmsDB, decimals: 2, unit: "")) → \(Fmt.db(fit.correctableAfterStats.rmsDB, decimals: 2, unit: "")) dB. "
                + (fit.summary ?? ChangeSummary.make(for: fit)).text
            profile = Profile(name: profileName.isEmpty ? "Measured profile" : profileName, kind: profileKind,
                              filters: fit.filters, preampDB: fit.preampDB, targetID: target.id,
                              targetCurve: targetResponse, measurements: [snapshot], notes: notes, source: .measured)
            if let s = fitSettings {
                profile.fitRecipe = ProfileRetargeting.recipe(settings: s, preset: preset.rawValue, usableRange: fitUsableRange,
                                                              measurementIDs: [snapshot.id])
            }
        }
        // T28: the fitted target is the first cached fit, so switching away and back is instant.
        profile.stashActiveFit(name: target.displayName, now: app.environment.now())
        if stereoFit != nil { profile = withArrivalAlignment(profile) }   // T43: delay the nearer speaker (if chosen)
        if let pc = phaseCorrectionStatus?.correction {                   // T83: opt-in phase correction
            profile.phaseCorrection = pc
            profile.notes += " Phase correction: \(pc.summary)."
        }
        if let sub = subwooferSetup, let bm = subwooferBassManagement {   // SB10: crossover + aligned subwoofer
            profile.bassManagement = bm
            let aligned = profile.setMainsDelay(forSubwoofer: sub.mainsDelayMS)
            profile.notes += " Subwoofer: \(bm.summary); \(sub.summary)."
                + (aligned ? "" : " The main speakers' delay was limited to 10 ms, so the sub is not fully aligned.")
        }
        if let n = hardwareSubwooferNote { profile.notes += " " + n }   // SB11
        if let m = o.movingMic { profile.notes += " " + m.description }   // T38
        if let mic = app.micCals.entry(id: micCalID) {
            profile.notes += " Mic calibration: \(mic.id)\(micCalInverted ? " (inverted)" : "")."
        }
        // The worst position's quality report (Codable since T20), kept with the profile for later review.
        let allPositions = o.positions + (rightOutcome?.positions ?? [])
        if let worst = allPositions.max(by: { $0.quality.verdict < $1.quality.verdict })?.quality,
           let json = try? JSONValue(encoding: worst) {
            profile.unknownFields[Self.qualityFieldKey] = json
        }
        let assignTo = assignToOutput ? outputDevice?.outputIdentity : nil
        do {
            savedProfile = try app.save(profile, assignTo: assignTo, dataSourceOnly: assignToDataSourceOnly)
            recordHistory()   // T37: keep the measurement in the output's history
            step = .save
            error = nil
        } catch {
            self.error = ErrorMapper.map(error, context: "Couldn't save the profile")
        }
    }

    /// T34: the per-position responses of one speaker for the profile's snapshot (nil for a single position).
    func positionSnapshots(right: Bool) -> [MeasurementSnapshot.PositionResponse]? {
        guard takes.count > 1 else { return nil }
        let out = takes.compactMap { t -> MeasurementSnapshot.PositionResponse? in
            guard let m = right ? t.right : t.left else { return nil }
            // Magnitude only: the average is a power average, phase isn't used.
            return .init(spot: t.spot, label: spotLabel(t.spot),
                         raw: FrequencyResponse(frequencies: m.response.frequencies, magnitudeDB: m.response.magnitudeDB))
        }
        return out.count > 1 ? out : nil
    }

    // MARK: Subwoofer (SB10)

    /// Explicit user action: sweep the subwoofer alone (plus the loopback output), full range, at the checked level,
    /// with the mic at the reference spot; then work out its level, delay, polarity and EQ (`refreshSubwoofer`).
    public func measureSubwoofer() async {
        guard !busy else { return }
        guard fit != nil, let channels = subwooferSweepChannels else { return refuse(.noFit) }
        do {
            subwooferMeasurement = try await sweepOnce(channels: channels, status: "Measuring the subwoofer…")
            savedProfile = nil; verification = nil; rightVerification = nil   // save again to keep the sub
            error = nil
            await refreshSubwoofer()
        } catch {
            self.error = ErrorMapper.map(error, context: "Subwoofer measurement")
        }
    }

    /// One sweep on `channels` at the checked level, analysed: the same guarded request as every other sweep (setup
    /// checks, level ceiling, physical-output confirmation, microphone permission). The caller checks `busy` first.
    func sweepOnce(channels: [Int], status: String) async throws -> PositionMeasurement {
        let (req, o) = try makeRequest(tail: 0.5, outputChannels: channels)
        try await ensureMicrophone()
        stopLiveMeter()
        let sweep = LogSweep(config: WizardAnalysis.sweepConfig(sampleRate: o.sampleRate, levelDBFS: levelDBFS,
                                                                duration: sweepDuration, repeats: sweepRepeats))
        busy = true
        defer { busy = false; statusText = nil; progress = 0 }
        statusText = status
        let ticker = startProgress(seconds: Double(sweep.playback.count) / o.sampleRate + req.tailSeconds)
        defer { ticker.cancel() }
        let micCal = effectiveMicCalibration
        let take = try await audio.playRecord(req, signal: sweep.playback)
        return try await Task.detached(priority: .userInitiated) {
            try WizardAnalysis.analyze(take: take, sweep: sweep, micCal: micCal)
        }.value
    }

    // MARK: Verify

    /// Explicit user action: play the sweep with the correction applied and compare with the target
    /// (left/right mode: each speaker with its own correction).
    public func runVerification() async {
        guard !busy else { return }
        guard let fit, let target = fitTarget, outcome != nil else { return refuse(.noFit) }
        do {
            let passes = sweepPasses
            let requests = try passes.map { try makeRequest(tail: 0.5, outputChannels: $0) }
            try await ensureMicrophone()
            guard let dev = outputDevice else { throw WizardRefusal.noOutputSelected }
            let sweep = LogSweep(config: WizardAnalysis.sweepConfig(sampleRate: dev.sampleRate, levelDBFS: levelDBFS,
                                                                    duration: sweepDuration, repeats: sweepRepeats))
            let fits: [FitResult] = stereoFit.map { [$0.left, $0.right] } ?? [fit]
            busy = true
            defer { busy = false; statusText = nil; progress = 0 }
            let micCal = effectiveMicCalibration
            let tolerance = verificationToleranceDB
            var results: [VerificationOutcome] = []
            for (k, (req, _)) in requests.enumerated() {
                let f = fits[min(k, fits.count - 1)]
                statusText = isLeftRight ? "Verifying the \(passLabel(k)) through its correction…" : "Verifying through the correction…"
                let signal = WizardAnalysis.correctedPlayback(sweep, eq: EQSettings(preampDB: f.preampDB, filters: f.filters))
                let ticker = startProgress(seconds: Double(signal.count) / dev.sampleRate + req.tailSeconds)
                defer { ticker.cancel() }
                let take = try await audio.playRecord(req, signal: signal)
                let band = f.band, predicted = f.predicted, regions = f.leftAloneRegions
                results.append(try await Task.detached(priority: .userInitiated) {
                    let m = try WizardAnalysis.analyze(take: take, sweep: sweep, micCal: micCal)
                    return WizardAnalysis.verify(response: m.response, target: target, band: band, predicted: predicted,
                                                 toleranceDB: tolerance, quality: m.quality.verdict,
                                                 usableRange: m.quality.usableRange, regions: regions)
                }.value)
            }
            verification = results.first
            rightVerification = isLeftRight && results.count > 1 ? results[1] : nil
            step = .verify
            error = nil
        } catch {
            self.error = ErrorMapper.map(error, context: "Verification")
        }
    }

    // MARK: Plots

    /// T34: the Measure step's overlay of every measured position plus the running average (left speaker in
    /// left/right mode; `right: true` for the right speaker).
    public func positionOverlayPlot(right: Bool = false) -> PlotModel? {
        let ms: [(spot: Int, measurement: PositionMeasurement)] = takes.compactMap { t in
            guard let m = right ? t.right : t.left else { return nil }
            return (t.spot, m)
        }
        let checks = WizardAnalysis.consistency(ms.map(\.measurement), usableRange: (right ? rightOutcome : outcome)?.usableRange)
        let rows = ms.enumerated().map { i, m in (spot: m.spot, measurement: m.measurement, flagged: checks?[i].trebleFlagged ?? false) }
        let avg = right ? rightOutcome : outcome
        return WizardAnalysis.positionOverlayPlot(takes: rows, average: avg?.response,
                                                  target: avg.flatMap { o in effectiveTarget?.response(on: o.response.frequencies) },
                                                  usableRange: avg?.usableRange)
    }

    public var resultPlot: PlotModel? {
        guard let o = outcome else { return nil }
        let t = effectiveTarget?.response(on: o.response.frequencies)
        if isLeftRight, let r = rightOutcome {
            return .stereoResponse(left: o.response, right: r.response, target: t, usableRange: usableRangeForFit)
        }
        return .response(raw: o.response, target: t, predicted: nil, usableRange: o.usableRange)
    }

    public var fitPlot: PlotModel? {
        guard let o = outcome, let fit else { return nil }
        if let st = stereoFit, let r = rightOutcome {
            // Regions both channels left alone (separate fits can differ; linked fits are identical).
            let shared = st.left.leftAloneRegions.filter { st.right.leftAloneRegions.contains($0) }
            return .stereoResponse(left: o.response, right: r.response, target: fit.alignedTarget,
                                   predictedLeft: st.left.predicted, predictedRight: st.right.predicted, usableRange: fit.band)
                .withRegions(shared)
        }
        return .response(raw: o.response, target: fit.alignedTarget, predicted: fit.predicted, usableRange: fit.band)
            .withRegions(fit.leftAloneRegions)
    }

    /// T32: the plain-language change summary per fitted channel ("Left: …" / "Right: …" for separate fits).
    public var changeSummaries: [String] {
        guard let fit else { return [] }
        if let st = stereoFit, st.mode == .separate {
            return [("Left", st.left), ("Right", st.right)].map { "\($0.0): " + ($0.1.summary ?? ChangeSummary.make(for: $0.1)).text }
        }
        return [(fit.summary ?? ChangeSummary.make(for: fit)).text]
    }

    public var verificationPlot: PlotModel? {
        guard let v = verification, let fit else { return nil }
        return .response(raw: nil, target: fit.alignedTarget, predicted: fit.predicted, verification: v.response, usableRange: v.band)
            .withRegions(v.regions)
    }

    /// Right speaker's verification plot (left/right mode).
    public var rightVerificationPlot: PlotModel? {
        guard let v = rightVerification, let f = stereoFit?.right else { return nil }
        return .response(raw: nil, target: f.alignedTarget, predicted: f.predicted, verification: v.response, usableRange: v.band)
            .withRegions(v.regions)
    }
}

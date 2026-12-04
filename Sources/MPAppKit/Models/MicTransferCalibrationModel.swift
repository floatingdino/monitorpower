import Foundation
import MPCore
import MPCurves
import MPMeasure
import MPProfile
import Observation

/// Why the mic-calibration flow refuses to continue, to play or to save. Each has a plain-language message.
public enum MicCalibrationRefusal: Error, Equatable, Sendable {
    /// A rule shared with the measurement wizard (devices, physical-output confirmation, level, permission, safe mode).
    case wizard(WizardRefusal)
    /// Side by side: the DUT and the reference mic must be on different input channels.
    case sameInputChannel
    /// Known response: no saved measurement / response file chosen.
    case noKnownResponse
    /// Substitution: the new mic can't be measured (or swapped in) before the reference mic was measured.
    case referenceNotMeasured
    /// Substitution: the reference was measured; confirm the swap before measuring the new mic.
    case swapNotConfirmed
    /// A measurement can't be used (clipped, sweep not found, too little above the noise).
    case measurementUnusable(String)
    /// Nothing derived yet.
    case nothingToSave
    /// The calibration needs a name (it becomes the file name).
    case noName
    /// "Use now" needs the calibration in the library first.
    case notSavedYet

    public var message: String {
        switch self {
        case .wizard(let w): return w.message
        case .sameInputChannel: return "The new mic and the reference mic must be on different input channels."
        case .noKnownResponse: return "Choose the saved measurement (or response file) of the speaker you are measuring."
        case .referenceNotMeasured: return "Measure the reference mic first; then swap in the new mic."
        case .swapNotConfirmed: return "Put the new mic exactly where the reference mic was, then click “I've swapped the mics”."
        case .measurementUnusable(let why): return "This measurement can't be used: \(why)"
        case .nothingToSave: return "There is no calibration to save yet."
        case .noName: return "Give the calibration a name (it becomes the file name)."
        case .notSavedYet: return "Save the calibration to the library first."
        }
    }
}

/// The guided "Calibrate a microphone" flow (T26 app UI): method → setup → level → measure → result → save.
///
/// The maths is `MPCurves.MicTransferCalibrator` (the core `mpcal miccal` uses); this model only collects the
/// measurements, through the same `MeasurementAudioRunning` service and `WizardAnalysis` the wizard uses, and
/// writes the result with `MicCalibration.fileText(style:…)`.
///
/// Safety rules (the wizard's, `AudioSafety`): nothing plays except from an explicit call (`playLevelCheck`,
/// `measureNext`); every play uses the current level, capped by the ceiling (default −40 dBFS, raised in 6 dB steps
/// up to −6 dBFS) and passed as `maxOutputGainDB`; a physical output needs `physicalOutputConfirmed`; a clipping
/// or silent level check blocks the sweep.
///
/// Substitution is a two-stage state machine (`SubstitutionStage`): reference → swap → dut → done. The level is
/// locked once the reference was measured (both mics must hear the same source level); the new mic gets its own
/// level check at that level before its sweep.
@MainActor
@Observable
public final class MicTransferCalibrationModel {
    public enum Step: Int, CaseIterable, Comparable, Sendable {
        case method, setup, level, measure, result, save
        public static func < (a: Step, b: Step) -> Bool { a.rawValue < b.rawValue }
        public var title: String {
            switch self {
            case .method: return "Method"
            case .setup: return "Setup"
            case .level: return "Level"
            case .measure: return "Measure"
            case .result: return "Result"
            case .save: return "Save"
            }
        }
    }

    /// Where a substitution calibration stands.
    public enum SubstitutionStage: Equatable, Sendable {
        /// Measure the calibrated reference mic.
        case reference
        /// Reference measured: swap in the new mic (same spot, same orientation), then confirm.
        case swap
        /// Measure the new mic (after its own level check).
        case dut
        /// Both measured.
        case done
    }

    /// A response known from earlier (the known-response method): a profile's stored measurement or an imported file.
    public struct KnownSource: Identifiable, Equatable, Sendable {
        public var id: String
        public var label: String
        public var response: FrequencyResponse
        public var usableRange: ClosedRange<Double>?
        public var effectiveSNR: FrequencyResponse?
    }

    /// One input channel's level-check reading.
    public struct ChannelReading: Equatable, Sendable {
        public var label: String
        public var channel: Int
        public var reading: LevelReading
    }

    @ObservationIgnored public let app: AppModel
    @ObservationIgnored private var audio: MeasurementAudioRunning { app.environment.audio }

    public private(set) var step: Step = .method
    public private(set) var busy = false
    public private(set) var progress: Double = 0
    public private(set) var statusText: String?
    public var error: UserFacingError?

    // MARK: Method
    public var method: MicTransferMethod = .substitution { didSet { if method != oldValue { pathChanged() } } }

    /// One plain sentence per method, for the method picker.
    public static func explanation(_ m: MicTransferMethod) -> String {
        switch m {
        case .sideBySide:
            return "Your calibrated mic and the new mic sit next to each other on two inputs and hear the same sweep at once."
        case .substitution:
            return "Measure the speaker with your calibrated mic, swap in the new mic at exactly the same spot, measure again."
        case .loopback:
            return "A cable from an output into a line input: calibrates the input itself against a perfectly flat source."
        case .knownResponse:
            return "A speaker you already measured with a calibrated mic: measure it again with the new mic in the same place."
        }
    }

    /// Short title per method.
    public static func title(_ m: MicTransferMethod) -> String {
        switch m {
        case .sideBySide: return "Reference mic, side by side"
        case .substitution: return "Reference mic, substitution"
        case .loopback: return "Loopback (line input)"
        case .knownResponse: return "Known speaker response"
        }
    }

    /// The order the methods are offered in.
    public static let methods: [MicTransferMethod] = [.sideBySide, .substitution, .loopback, .knownResponse]

    // MARK: Setup
    public private(set) var devices: [DeviceSummary] = []
    public var outputUID: String? { didSet { if outputUID != oldValue { outputChanged() } } }
    public var outputChannels: Set<Int> = [0] { didSet { if outputChannels != oldValue { pathChanged() } } }
    public var inputUID: String? { didSet { if inputUID != oldValue { inputChanged() } } }
    /// Input channel of the mic (or line input) being calibrated.
    public var dutChannel: Int = 0 { didSet { if dutChannel != oldValue { pathChanged() } } }
    /// Input channel of the reference mic (side by side only).
    public var referenceChannel: Int = 1 { didSet { if referenceChannel != oldValue { pathChanged() } } }
    /// The reference mic's calibration file (reference-mic methods).
    public var referenceCalID: String? {
        didSet {
            guard referenceCalID != oldValue else { return }
            referenceCalInverted = referenceCalID.map { app.settings.settings.invertedMicCalibrations.contains($0) } ?? false
            resultInputsChanged()
        }
    }
    /// The reference calibration file stores the correction rather than the response (remembered per file, like the wizard).
    public var referenceCalInverted = false { didSet { if referenceCalInverted != oldValue { rememberInversion(); resultInputsChanged() } } }
    /// Known-response method: the chosen `KnownSource.id`.
    public var knownSourceID: String? { didSet { if knownSourceID != oldValue { resultInputsChanged() } } }
    public private(set) var importedKnownSources: [KnownSource] = []
    public var sweepDuration: Double = 6 { didSet { if sweepDuration != oldValue { pathChanged() } } }
    /// Back-to-back sweeps per take, synchronously averaged (1…8), like the wizard.
    public var sweepRepeats: Int = 1 { didSet { if sweepRepeats != oldValue { pathChanged() } } }
    /// Separate sweeps per mic, compared with each other (repeatability check) and averaged (1…4).
    public var takes: Int = 2 { didSet { if takes != oldValue { pathChanged() } } }
    public static let takeRange: ClosedRange<Int> = 1...4
    public var physicalOutputConfirmed = false

    // MARK: Level
    public private(set) var levelDBFS: Double = AudioSafety.defaultCeilingDBFS
    public private(set) var ceilingDBFS: Double = AudioSafety.defaultCeilingDBFS
    public var fineLevelSteps = false
    /// Last level check, one reading per recorded channel (the new mic first).
    public private(set) var readings: [ChannelReading] = []

    // MARK: Measure
    public private(set) var substitutionStage: SubstitutionStage = .reference
    public private(set) var referenceTakes: [PositionMeasurement] = []
    public private(set) var dutTakes: [PositionMeasurement] = []

    // MARK: Result
    public private(set) var result: MicTransferResult?
    /// Why no calibration could be derived (shown on the result step instead of a result).
    public private(set) var resultProblem: String?

    // MARK: Save
    public var calibrationName = ""
    public var serialNumber = ""
    public var fileStyle: MicCalibrationFileStyle = .rew
    public private(set) var savedEntry: MicCalEntry?
    public private(set) var exportedURL: URL?
    /// The saved calibration was made the input's calibration ("use now").
    public private(set) var assignedToInput = false

    public init(app: AppModel) {
        self.app = app
        let s = app.settings.settings
        sweepDuration = WizardAnalysis.sweepDurations.contains(s.sweepDuration) ? s.sweepDuration : 6
        refreshDevices()
        if let o = s.lastMeasurementOutputUID, outputs.contains(where: { $0.uid == o }) { outputUID = o }
        else { outputUID = outputs.first(where: \.isDefaultOutput)?.uid ?? outputs.first?.uid }
        if let i = s.lastMeasurementInputUID, inputs.contains(where: { $0.uid == i }) { inputUID = i }
        else { inputUID = inputs.first(where: \.isDefaultInput)?.uid ?? inputs.first?.uid }
        outputChanged(); inputChanged()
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
        pathChanged()
    }

    private func inputChanged() {
        if let d = inputDevice {
            if dutChannel >= d.inputChannels { dutChannel = 0 }
            if referenceChannel >= d.inputChannels || referenceChannel == dutChannel {
                referenceChannel = d.inputChannels > 1 ? (dutChannel == 0 ? 1 : 0) : 0
            }
        }
        pathChanged()
    }

    private func rememberInversion() {
        guard let id = referenceCalID else { return }
        let on = referenceCalInverted
        app.settings.update { s in
            s.invertedMicCalibrations.removeAll { $0 == id }
            if on { s.invertedMicCalibrations.append(id) }
        }
    }

    /// Anything that changes what is played or recorded makes the level reading and the measurements stale.
    private func pathChanged() {
        readings = []
        guard !busy else { return }
        if !referenceTakes.isEmpty || !dutTakes.isEmpty || result != nil || resultProblem != nil { discardMeasurements() }
    }

    /// The reference calibration or known source changed: re-derive from the measurements already taken.
    private func resultInputsChanged() {
        guard !busy, result != nil || resultProblem != nil else { return }
        deriveIfComplete()
    }

    /// The reference mic's calibration with the invert option applied.
    public var effectiveReferenceCalibration: MicCalibration? {
        guard method.usesReferenceMic else { return nil }
        return app.micCals.entry(id: referenceCalID)?.calibration.withInversion(referenceCalInverted)
    }

    /// Import a calibration file for the reference mic and select it.
    public func importReferenceCal(from url: URL) {
        do {
            referenceCalID = try app.micCals.importFile(url).id
            app.micCalibrationsChanged()
        } catch {
            self.error = ErrorMapper.map(error, context: "Couldn't read the calibration file")
        }
    }

    // MARK: Known sources

    /// Responses the known-response method can use: imported files, then every measurement stored in a profile.
    public var knownSources: [KnownSource] {
        var out = importedKnownSources
        for p in app.profiles where !p.measurements.isEmpty {
            let q = p.unknownFields[MeasurementWizardModel.qualityFieldKey].flatMap { try? $0.decode(as: QualityReport.self) }
            for m in p.measurements {
                out.append(KnownSource(id: "profile:\(p.id.uuidString):\(m.id.uuidString)",
                                       label: m.label.isEmpty ? p.name : "\(p.name) — \(m.label)",
                                       response: m.raw, usableRange: q?.usableRange, effectiveSNR: q?.effectiveSNR))
            }
        }
        return out
    }

    public var knownSource: KnownSource? { knownSourceID.flatMap { id in knownSources.first { $0.id == id } } }

    /// Import a known speaker response: an `mpcal` measurement JSON (keeps its usable range and SNR) or a response
    /// table (REW / AutoEq / CSV text).
    public func importKnownResponse(from url: URL) {
        do {
            let source = try Self.loadKnownSource(url)
            importedKnownSources.removeAll { $0.id == source.id }
            importedKnownSources.insert(source, at: 0)
            knownSourceID = source.id
        } catch {
            self.error = ErrorMapper.map(error, context: "Couldn't read the response file")
        }
    }

    /// Minimal view of an `mpcal` measurement document (the full type lives in the CLI target).
    private struct MeasurementJSON: Decodable {
        struct Quality: Decodable {
            struct Range: Decodable { var low: Double; var high: Double }
            struct Band: Decodable { var centerFrequency: Double; var effectiveSNRDB: Double? }
            var usableRange: Range?
            var bandSNR: [Band]?
        }
        var response: FrequencyResponse
        var quality: Quality?
    }

    static func loadKnownSource(_ url: URL) throws -> KnownSource {
        let id = "file:" + url.standardizedFileURL.path
        if url.pathExtension.lowercased() == "json" {
            let doc = try JSONDecoder().decode(MeasurementJSON.self, from: Data(contentsOf: url))
            let r = FrequencyResponse(frequencies: doc.response.frequencies, magnitudeDB: doc.response.magnitudeDB)
            let usable = doc.quality?.usableRange.flatMap { $0.high > $0.low ? $0.low...$0.high : nil }
            var f: [Double] = [], v: [Double] = []
            for b in (doc.quality?.bandSNR ?? []).sorted(by: { $0.centerFrequency < $1.centerFrequency }) {
                guard let s = b.effectiveSNRDB, s.isFinite, b.centerFrequency > 0, f.last.map({ b.centerFrequency > $0 }) ?? true else { continue }
                f.append(b.centerFrequency); v.append(s)
            }
            let snr = f.count >= 2 ? FrequencyResponse(frequencies: f, magnitudeDB: v) : nil
            return KnownSource(id: id, label: url.lastPathComponent, response: r, usableRange: usable, effectiveSNR: snr)
        }
        let table = try ResponseFileParser.parse(contentsOf: url)
        return KnownSource(id: id, label: url.lastPathComponent,
                           response: FrequencyResponse(frequencies: table.response.frequencies, magnitudeDB: table.response.magnitudeDB))
    }

    // MARK: Channels and guidance

    /// Input channels each sweep records: the new mic first, then the reference mic (side by side).
    public var recordedChannels: [Int] { method == .sideBySide ? [dutChannel, referenceChannel] : [dutChannel] }

    /// Label of what is currently on the DUT channel ("Reference mic" during a substitution's first stage).
    private func channelLabel(_ index: Int) -> String {
        if index == 1 { return "Reference mic" }
        switch method {
        case .loopback: return "Line input"
        case .substitution: return substitutionStage == .reference ? "Reference mic" : "New mic"
        default: return "New mic"
        }
    }

    /// Placement and wiring advice for the chosen method.
    public var placementGuidance: [String] {
        switch method {
        case .sideBySide:
            return ["Put both capsules as close together as possible (touching), the same distance from the speaker and pointing the same way.",
                    "Measure close to the speaker (30–50 cm) and away from walls, desk and stands, so reflections reach both mics alike.",
                    "Same gain on both inputs if you can. For the best result, swap the two mics and calibrate again; compare the files."]
        case .substitution:
            return ["Use a stand or jig so the new mic's capsule goes exactly where the reference capsule was, pointing the same way.",
                    "Measure close to the speaker (30–50 cm), away from surfaces; don't move the speaker, stand or anything else between the two sweeps.",
                    "Keep the interface gain the same for both mics. The level is locked after the reference sweep."]
        case .loopback:
            return ["Connect a cable from the chosen output straight into the input being calibrated (no speaker, no mic).",
                    "The result is that input chain's own response (and the output's), relative to a flat electrical signal.",
                    "Start very quiet: line inputs clip easily. Mic inputs need a pad or the gain all the way down."]
        case .knownResponse:
            return ["Put the new mic exactly where the calibrated mic was when the saved measurement was made, pointing the same way.",
                    "Same speaker, same volume setting, same output channels; nothing in the room moved.",
                    "The level difference is only relative to that saved measurement, not an absolute sensitivity."]
        }
    }

    /// Non-blocking caveats about the setup (shown in setup and on the result).
    public var setupWarnings: [String] {
        var out: [String] = []
        if method.usesReferenceMic, referenceCalID == nil {
            out.append("No calibration file for the reference mic: the result will be relative to an uncalibrated mic.")
        }
        return out
    }

    // MARK: Validation

    /// Everything that blocks leaving setup (and any play). Empty = OK.
    public var setupProblems: [MicCalibrationRefusal] {
        guard let o = outputDevice else { return [.wizard(.noOutputSelected)] }
        guard let i = inputDevice else { return [.wizard(.noInputSelected)] }
        var out: [MicCalibrationRefusal] = []
        if outputChannels.isEmpty { out.append(.wizard(.noOutputChannels)) }
        if let bad = outputChannels.first(where: { $0 >= o.outputChannels }) {
            out.append(.wizard(.channelOutOfRange("Output channel \(bad + 1) doesn't exist on \(o.name).")))
        }
        if dutChannel >= i.inputChannels || dutChannel < 0 {
            out.append(.wizard(.channelOutOfRange("Input channel \(dutChannel + 1) doesn't exist on \(i.name).")))
        }
        if method == .sideBySide {
            if referenceChannel >= i.inputChannels || referenceChannel < 0 {
                out.append(.wizard(.channelOutOfRange("Input channel \(referenceChannel + 1) (reference mic) doesn't exist on \(i.name).")))
            }
            if referenceChannel == dutChannel { out.append(.sameInputChannel) }
        }
        if method == .knownResponse, knownSource == nil { out.append(.noKnownResponse) }
        if abs(o.sampleRate - i.sampleRate) > 0.5 { out.append(.wizard(.sampleRateMismatch(output: o.sampleRate, input: i.sampleRate))) }
        if !o.isVirtual && !physicalOutputConfirmed { out.append(.wizard(.physicalOutputNotConfirmed(deviceName: o.name))) }
        return out
    }

    public var canLeaveSetup: Bool { setupProblems.isEmpty }

    // MARK: Navigation

    public func goTo(_ s: Step) {
        guard !busy else { return }
        switch s {
        case .method, .setup: break
        case .level: guard canLeaveSetup else { return refuse(setupProblems.first ?? .wizard(.noOutputSelected)) }
        case .measure: guard canLeaveSetup else { return refuse(setupProblems.first ?? .wizard(.noOutputSelected)) }
        case .result: guard result != nil || resultProblem != nil else { return }
        case .save: guard result != nil else { return refuse(.nothingToSave) }
        }
        error = nil
        step = s
    }

    public func back() {
        guard let prev = Step(rawValue: step.rawValue - 1), !busy else { return }
        step = prev
    }

    private func refuse(_ r: MicCalibrationRefusal) { error = ErrorMapper.map(r) }

    // MARK: Level

    /// Substitution: the level is fixed once the reference mic was measured.
    public var levelLocked: Bool { method == .substitution && !referenceTakes.isEmpty }
    public var canRaiseLevel: Bool { !levelLocked && levelDBFS < ceilingDBFS }
    public var canRaiseCeiling: Bool { !levelLocked && ceilingDBFS < AudioSafety.hardMaxDBFS }
    public var levelStepDB: Double { fineLevelSteps ? AudioSafety.fineLevelStep : AudioSafety.levelStep }

    public func raiseLevel() {
        guard !levelLocked else { return }
        levelDBFS = AudioSafety.raisedLevel(levelDBFS, ceiling: ceilingDBFS, step: levelStepDB); readings = []
    }
    public func lowerLevel() {
        guard !levelLocked else { return }
        levelDBFS = AudioSafety.loweredLevel(levelDBFS, step: levelStepDB); readings = []
    }
    /// Explicitly allow louder playback (does not change the level itself).
    public func raiseCeiling() {
        guard !levelLocked else { return }
        ceilingDBFS = AudioSafety.raisedCeiling(ceilingDBFS)
    }

    /// The readings apply to the current level and signal path.
    public var readingIsCurrent: Bool { !readings.isEmpty && readings.allSatisfy { $0.reading.levelDBFS == levelDBFS } }

    public var levelRefusal: MicCalibrationRefusal? {
        guard readingIsCurrent else { return .wizard(.levelNotChecked) }
        if readings.contains(where: { $0.reading.verdict == .clipping }) { return .wizard(.inputClipping) }
        if readings.contains(where: { $0.reading.verdict == .noSignal }) { return .wizard(.noInputSignal) }
        return nil
    }

    /// Builds the guarded play request for the current setup and level.
    func makeRequest(tail: Double) throws -> (PlayRecordRequest, DeviceSummary) {
        if let p = setupProblems.first { throw p }
        guard let o = outputDevice, let i = inputDevice else { throw MicCalibrationRefusal.wizard(.noOutputSelected) }
        let ceiling = AudioSafety.sessionCeiling(level: levelDBFS, ceiling: ceilingDBFS)
        guard ceiling <= AudioSafety.hardMaxDBFS else { throw MicCalibrationRefusal.wizard(.levelAboveHardMaximum) }
        let req = PlayRecordRequest(outputUID: o.uid, outputChannels: outputChannels.sorted(), inputUID: i.uid,
                                    inputChannels: recordedChannels, sampleRate: o.sampleRate, maxOutputGainDB: ceiling,
                                    allowPhysicalOutput: !o.isVirtual && physicalOutputConfirmed, tailSeconds: tail)
        return (req, o)
    }

    private func ensureMicrophone() async throws {
        if app.safeMode { throw MicCalibrationRefusal.wizard(.safeMode) }
        switch app.environment.permissions.microphone() {
        case .granted: return
        case .denied: throw MicCalibrationRefusal.wizard(.microphonePermissionDenied)
        case .notDetermined, .unknown:
            if !(await app.environment.permissions.requestMicrophone()) { throw MicCalibrationRefusal.wizard(.microphonePermissionDenied) }
        }
    }

    /// Explicit user action: play the 1 s level-check burst at the current level and read every recorded channel.
    public func playLevelCheck() async {
        guard !busy else { return }
        do {
            if method == .substitution, substitutionStage == .swap { throw MicCalibrationRefusal.swapNotConfirmed }
            let (req, o) = try makeRequest(tail: 0.3)
            try await ensureMicrophone()
            busy = true; statusText = "Playing test signal at \(Fmt.dbfs(levelDBFS))…"
            defer { busy = false; statusText = nil }
            let signal = WizardAnalysis.levelCheckSignal(sampleRate: o.sampleRate, levelDBFS: levelDBFS)
            let take = try await audio.playRecord(req, signal: signal)
            guard take.recording.count >= req.inputChannels.count else { throw MeasurementError.emptyInput }
            readings = req.inputChannels.enumerated().map { k, c in
                ChannelReading(label: channelLabel(k), channel: c,
                               reading: LevelReading.evaluate(recording: take.recording[k], levelDBFS: levelDBFS))
            }
            if step < .level { step = .level }
            error = nil
        } catch {
            self.error = ErrorMapper.map(error, context: "Level check")
        }
    }

    // MARK: Measuring

    /// Playback time of everything still to measure, seconds.
    public var estimatedTotalSeconds: Double {
        let sides = method == .substitution && substitutionStage == .reference ? 2 : 1
        return Double(sides * takes) * WizardAnalysis.passSeconds(duration: sweepDuration, repeats: sweepRepeats,
                                                                  sampleRate: outputDevice?.sampleRate ?? 48_000)
    }

    public var estimatedTimeText: String {
        let t = Int(estimatedTotalSeconds.rounded())
        let time = t >= 60 ? "\(t / 60) min \(t % 60) s" : "\(t) s"
        let per = SweepSettings(duration: sweepDuration, repeats: sweepRepeats).label
        let what = (method == .substitution ? "each mic: " : "") + "\(takes) × \(per) sweep" + (takes > 1 ? "s" : "")
        return "≈ \(time) of playback (\(what))"
    }

    /// What the next measurement click measures, for the button and the status line.
    public var nextMeasurementTitle: String {
        switch method {
        case .substitution:
            switch substitutionStage {
            case .reference: return "Measure the reference mic"
            case .swap: return "Swap the mics first"
            case .dut, .done: return "Measure the new mic"
            }
        case .sideBySide: return "Measure both mics"
        case .loopback: return "Measure the input"
        case .knownResponse: return "Measure the new mic"
        }
    }

    /// Explicit user action: sweep the next side (`takes` sweeps). Side by side records both mics at once;
    /// substitution measures the reference, then (after `confirmSwap` and a level check) the new mic.
    /// When everything is measured the calibration is derived and the flow moves to `.result`.
    public func measureNext() async {
        guard !busy else { return }
        if method == .substitution, substitutionStage == .swap { return refuse(.swapNotConfirmed) }
        if let p = setupProblems.first { return refuse(p) }
        if let r = levelRefusal { return refuse(r) }
        do {
            let (req, o) = try makeRequest(tail: 0.5)
            try await ensureMicrophone()
            let sweep = LogSweep(config: WizardAnalysis.sweepConfig(sampleRate: o.sampleRate, levelDBFS: levelDBFS,
                                                                    duration: sweepDuration, repeats: sweepRepeats))
            if step < .measure { step = .measure }
            busy = true
            defer { busy = false; statusText = nil; progress = 0 }
            let channels = req.inputChannels.count
            var perChannel = [[PositionMeasurement]](repeating: [], count: channels)
            for k in 0..<takes {
                statusText = "\(nextMeasurementTitle.replacingOccurrences(of: "Measure", with: "Measuring"))" + (takes > 1 ? " — sweep \(k + 1) of \(takes)…" : "…")
                let ticker = startProgress(seconds: Double(sweep.playback.count) / o.sampleRate + req.tailSeconds)
                defer { ticker.cancel() }
                let take = try await audio.playRecord(req, signal: sweep.playback)
                guard take.recording.count >= channels else { throw MeasurementError.emptyInput }
                let analysed = try await Task.detached(priority: .userInitiated) {
                    try (0..<channels).map { c in
                        try WizardAnalysis.analyze(take: RecordedTake(recording: [take.recording[c]], sampleRate: take.sampleRate,
                                                                      appliedGainDB: take.appliedGainDB, overloadCount: take.overloadCount,
                                                                      discontinuityCount: take.discontinuityCount),
                                                   sweep: sweep, micCal: nil)
                    }
                }.value
                for c in 0..<channels { perChannel[c].append(analysed[c]) }
            }
            // Refuse unusable takes (clipped, sweep not found, too little above the noise) before deriving anything.
            for (c, ms) in perChannel.enumerated() {
                for m in ms {
                    if let why = try WizardAnalysis.combine([m], sampleRate: o.sampleRate).refusalReason {
                        throw MicCalibrationRefusal.measurementUnusable((channels > 1 ? "\(channelLabel(c).lowercased()): " : "") + why)
                    }
                }
            }
            app.settings.update {
                $0.lastMeasurementOutputUID = o.uid
                $0.lastMeasurementInputUID = self.inputUID
            }
            switch method {
            case .sideBySide:
                dutTakes = perChannel[0]; referenceTakes = perChannel[1]
            case .substitution:
                if substitutionStage == .reference {
                    referenceTakes = perChannel[0]
                    substitutionStage = .swap
                    readings = []
                } else {
                    dutTakes = perChannel[0]
                    substitutionStage = .done
                }
            case .loopback, .knownResponse:
                dutTakes = perChannel[0]
            }
            error = nil
            deriveIfComplete()
        } catch {
            self.error = ErrorMapper.map(error, context: "Measurement")
        }
    }

    /// Substitution: the reference is measured and the new mic is in place. Moves to the new mic's level check
    /// (same level, which stays locked).
    public func confirmSwap() {
        guard !busy else { return }
        guard method == .substitution, substitutionStage == .swap else {
            return refuse(method == .substitution && referenceTakes.isEmpty ? .referenceNotMeasured : .swapNotConfirmed)
        }
        substitutionStage = .dut
        readings = []
        error = nil
        step = .level
    }

    /// Discards every measurement (and the result) and returns to the level step (substitution: to the reference mic).
    public func measureAgain() {
        guard !busy else { return }
        discardMeasurements()
        if step > .level { step = .level }
    }

    private func discardMeasurements() {
        referenceTakes = []; dutTakes = []
        substitutionStage = .reference
        result = nil; resultProblem = nil
        savedEntry = nil; exportedURL = nil; assignedToInput = false
        readings = []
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

    // MARK: Derivation

    /// Everything the chosen method needs has been measured.
    public var measurementsComplete: Bool {
        switch method {
        case .sideBySide, .substitution: return !dutTakes.isEmpty && !referenceTakes.isEmpty
        case .loopback, .knownResponse: return !dutTakes.isEmpty
        }
    }

    /// A transfer input from the takes of one mic: the uncalibrated responses with their usable range and effective
    /// SNR, combined (dB mean, repeat spread) by the core.
    static func transferInput(_ takes: [PositionMeasurement]) -> MicTransferInput? {
        MicTransferInput.combining(takes.map { m in
            MicTransferInput(response: FrequencyResponse(frequencies: m.uncalibrated.frequencies, magnitudeDB: m.uncalibrated.magnitudeDB),
                             usableRange: m.quality.usableRange, effectiveSNR: m.quality.effectiveSNR)
        })
    }

    /// Runs `MicTransferCalibrator.derive` on the measurements (no-op until they are complete) and shows the result.
    func deriveIfComplete() {
        guard measurementsComplete, let dut = Self.transferInput(dutTakes) else { return }
        var reference: MicTransferInput?
        switch method {
        case .sideBySide, .substitution: reference = Self.transferInput(referenceTakes)
        case .loopback: reference = nil
        case .knownResponse:
            reference = knownSource.map { MicTransferInput(response: $0.response, usableRange: $0.usableRange, effectiveSNR: $0.effectiveSNR) }
        }
        savedEntry = nil; exportedURL = nil; assignedToInput = false
        do {
            if method == .knownResponse, reference == nil { throw MicCalibrationRefusal.noKnownResponse }
            result = try MicTransferCalibrator.derive(dut: dut, reference: reference,
                                                      referenceCalibration: effectiveReferenceCalibration, method: method)
            resultProblem = nil
            if calibrationName.isEmpty { calibrationName = defaultName }
        } catch let e as MicCalibrationRefusal {
            result = nil; resultProblem = e.message
        } catch {
            result = nil
            resultProblem = "No calibration could be derived: " + ((error as? LocalizedError)?.errorDescription ?? "\(error)") + "."
        }
        step = .result
    }

    /// Plain-language headline of the result.
    public var resultHeadline: String? {
        if let p = resultProblem { return p }
        guard let r = result else { return nil }
        return "Trustworthy over \(Fmt.range(r.trustedRange))" + (r.warnings.isEmpty ? "." : " — with \(r.warnings.count) warning\(r.warnings.count == 1 ? "" : "s").")
    }

    /// The result's figures as label/value rows.
    public var resultFacts: [(label: String, value: String)] {
        guard let r = result else { return [] }
        var out: [(String, String)] = [
            ("Method", Self.title(r.method)),
            ("Trustworthy range", Fmt.range(r.trustedRange)),
            ("Level vs reference at \(Fmt.hz(r.calibration.sensitivityFrequencyHz ?? 1000))", Fmt.db(r.offsetDB, decimals: 2)),
            ("Smoothing", r.smoothing.description),
        ]
        if let s = r.repeatSpreadDB { out.append(("Spread between sweeps", Fmt.db(s, decimals: 2).replacingOccurrences(of: "+", with: ""))) }
        if let x = r.reflectionRippleDB { out.append(("Unsmoothed ripple", Fmt.db(x, decimals: 2, unit: " dB RMS").replacingOccurrences(of: "+", with: ""))) }
        if let cal = app.micCals.entry(id: referenceCalID), method.usesReferenceMic {
            out.append(("Reference calibration", cal.displayName + (referenceCalInverted ? " (inverted)" : "")))
        }
        if method == .knownResponse, let k = knownSource { out.append(("Known response", k.label)) }
        return out
    }

    /// The derived curve, untrusted regions shaded (and the curve before it was held flat there, dotted).
    public var resultPlot: PlotModel? {
        guard let r = result else { return nil }
        return .micCalibration(calibration: r.calibration.response, unheld: r.unheld, trustedRange: r.trustedRange)
    }

    // MARK: Save

    /// "Line input 2 (Studio Interface)" / "New mic on input 1".
    public var defaultName: String {
        let input = "input \(dutChannel + 1)"
        switch method {
        case .loopback: return "\(inputDevice?.name ?? "Interface") \(input) loopback cal"
        default: return "Mic on \(inputDevice?.name ?? "interface") \(input) transfer cal"
        }
    }

    /// The calibration as it will be written: the result with the serial number.
    public var calibrationToSave: MicCalibration? {
        guard var cal = result?.calibration else { return nil }
        let sn = serialNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        cal.serialNumber = sn.isEmpty ? nil : sn
        return cal
    }

    /// `*` comment lines written into the file.
    public var fileComments: [String] {
        guard let r = result else { return [] }
        var c = [
            "MonitorPower mic transfer calibration (\(r.method.displayName))",
            "Normalised to 0 at \(Fmt.hz(r.calibration.sensitivityFrequencyHz ?? 1000)); header level = DUT minus reference there: \(Fmt.db(r.offsetDB, decimals: 2)) (relative, not absolute)",
            "Trustworthy from \(Fmt.range(r.trustedRange)); held flat outside",
            "Smoothing: \(r.smoothing)",
        ]
        if let cal = app.micCals.entry(id: referenceCalID), method.usesReferenceMic {
            c.append("Reference mic calibration: \(cal.id)" + (referenceCalInverted ? " (inverted)" : ""))
        }
        if method == .knownResponse, let k = knownSource { c.append("Known response: \(k.label)") }
        let name = calibrationName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { c.append("Name: \(name)") }
        return c
    }

    /// The file text for the chosen layout (nil without a result).
    public var fileText: String? {
        calibrationToSave?.fileText(style: fileStyle, comments: fileComments)
    }

    /// File name for the name field: path separators and leading dots removed, `.txt` added.
    public var fileName: String? {
        var n = calibrationName.trimmingCharacters(in: .whitespacesAndNewlines)
        n = String(n.map { "/:\\".contains($0) ? "-" : $0 })
        while n.hasPrefix(".") { n.removeFirst() }
        guard !n.isEmpty else { return nil }
        let lower = n.lowercased()
        return lower.hasSuffix(".txt") || lower.hasSuffix(".cal") ? n : n + ".txt"
    }

    /// Writes the calibration into the app's calibration library (Options → Microphones), so the wizard can use it.
    public func saveToLibrary() {
        guard let text = fileText else { return refuse(.nothingToSave) }
        guard let name = fileName else { return refuse(.noName) }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("MonitorPowerMicCal-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: dir) }
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(name)
            try text.write(to: url, atomically: true, encoding: .utf8)
            let entry = try app.micCals.importFile(url)
            // The file stores the mic's response: never treat it as inverted (a stale flag from a removed file of the same name).
            app.settings.update { $0.invertedMicCalibrations.removeAll { $0 == entry.id } }
            savedEntry = entry
            assignedToInput = false
            app.micCalibrationsChanged()
            error = nil
            if step < .save { step = .save }
        } catch {
            self.error = ErrorMapper.map(error, context: "Couldn't save the calibration")
        }
    }

    /// Writes a copy of the calibration file to `url` (a location the user chose).
    public func exportCopy(to url: URL) {
        guard let text = fileText else { return refuse(.nothingToSave) }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            exportedURL = url
            error = nil
        } catch {
            self.error = ErrorMapper.map(error, context: "Couldn't write the file")
        }
    }

    /// "Use this calibration for <input> now".
    public var useNowTitle: String { "Use this calibration for \(inputDevice?.name ?? "this input") now" }

    /// Makes the saved calibration the calibration of the input the new mic is on (what the wizard picks for it).
    public func useForInputNow() {
        guard let entry = savedEntry else { return refuse(.notSavedYet) }
        guard let uid = inputUID else { return refuse(.wizard(.noInputSelected)) }
        app.assignMicCalibration(entry.id, toInputUID: uid)
        assignedToInput = true
        error = nil
    }
}

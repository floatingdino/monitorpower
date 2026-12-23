import Foundation
import RTCore
import RTFit
import RTMeasure
import RTProfile

// SB11: the wizard's "Sub setup" step, for a subwoofer that plays from the main speakers' outputs through its own
// crossover (docs/subwoofers.md). Roomtone has no crossover to apply there, so the step advises the hardware instead:
// from a sweep of the main speakers alone and one of the subwoofer alone it works out where to set the sub's low-pass,
// volume and phase switch so the two together need the least correction, then a sweep of both reads back where the
// controls actually are. The usual measurement and fit follow, on the finished speaker system.

/// How the subwoofer is connected (Setup).
public enum SubwooferConnection: String, CaseIterable, Identifiable, Sendable {
    case none, ownOutput, mainOutputs
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .none: return "None"
        case .ownOutput: return "On its own output (Roomtone does the crossover)"
        case .mainOutputs: return "On the main speakers' outputs (its own crossover)"
        }
    }
}

/// What the check sweep (mains and sub together) says about the controls.
public struct WizardHardwareCheck: Sendable {
    /// Where the controls are, read from the sweep.
    public var reading: SubwooferHardwareAdvisor.Reading
    /// Reading − advice: volume, dB (> 0: too loud), and low-pass, Hz (> 0: too high).
    public var gainOffDB: Double
    public var lowPassOffHz: Double
    /// The phase switch is the other way round from the advice (false when polarity isn't known).
    public var polarityWrong: Bool
    /// The measured sum, dB.
    public var measured: FrequencyResponse
    /// RMS deviation of the measured sum from the target over the advice's band, dB.
    public var errorDB: Double
    /// What to turn, one line each (empty when the controls match the advice).
    public var instructions: [String]

    public var matches: Bool { instructions.isEmpty }

    /// Volume within this of the advice counts as set, dB.
    public static let gainToleranceDB = 1.5
    /// Low-pass within this fraction of the advice (at least 10 Hz) counts as set.
    public static let lowPassTolerance = 0.15
    /// A model that misses the measurement by more than this explains nothing, dB RMS.
    public static let maxResidualDB = 3.0
}

extension MeasurementWizardModel {
    /// The subwoofer shares the main speakers' outputs, so the run has a Sub setup step.
    public var hasSharedSubwoofer: Bool { subwooferOnMainOutputs }

    /// The Setup picker: none, a sub on its own output (`subwooferChannel`) or one on the main outputs.
    public var subwooferConnection: SubwooferConnection {
        get { subwooferOnMainOutputs ? .mainOutputs : (subwooferChannel != nil ? .ownOutput : .none) }
        set {
            guard newValue != subwooferConnection else { return }
            switch newValue {
            case .none: subwooferOnMainOutputs = false; subwooferChannel = nil
            case .mainOutputs: subwooferOnMainOutputs = true
            case .ownOutput:
                // The first output that is neither a main speaker nor the loopback (else the first, flagged in Setup).
                let taken = mainSpeakerChannels.union(loopbackOutputChannel.map { [$0] } ?? [])
                subwooferChannel = (0..<(outputDevice?.outputChannels ?? 1)).first { !taken.contains($0) } ?? 0
            }
        }
    }

    /// The Sub setup step's sweeps play on every measured channel at once (and the loopback output), as music does.
    public var hardwareSweepChannels: [Int] { levelCheckChannels }

    /// Both sweeps carry their arrival against the loopback, so the phase switch can be part of the advice.
    public var hardwareHasTimingReference: Bool {
        guard let m = hardwareMains, let s = hardwareSubwoofer else { return loopbackChannel != nil }
        return m.acousticDelaySamples != nil && s.acousticDelaySamples != nil
    }

    func clearHardwareSubwoofer() {
        hardwareMains = nil; hardwareSubwoofer = nil; hardwareAdvice = nil; hardwareCheck = nil; hardwareProblem = nil
    }

    private var hardwareOptions: SubwooferHardwareAdvisor.Options {
        .init(slope: subwooferLowPassSlope, sampleRate: outputDevice?.sampleRate ?? 48_000)
    }

    /// Mains and sub for the advisor: on the mains' arrival as the common time when both sweeps have a loopback
    /// reference, magnitudes only otherwise.
    private var hardwareResponses: (mains: FrequencyResponse, sub: FrequencyResponse)? {
        guard let m = hardwareMains, let s = hardwareSubwoofer else { return nil }
        let fs = outputDevice?.sampleRate ?? 48_000
        if let dm = m.acousticDelaySamples, let ds = s.acousticDelaySamples, m.response.phaseDeg != nil, let ph = s.response.phaseDeg {
            let late = Double(ds - dm) / fs
            let shifted = zip(s.response.frequencies, ph).map { FrequencyResponse.wrapPhase($1 - 360 * $0 * late) }
            return (m.response, FrequencyResponse(frequencies: s.response.frequencies, magnitudeDB: s.response.magnitudeDB, phaseDeg: shifted))
        }
        func magnitude(_ r: FrequencyResponse) -> FrequencyResponse { FrequencyResponse(frequencies: r.frequencies, magnitudeDB: r.magnitudeDB) }
        return (magnitude(m.response), magnitude(s.response))
    }

    /// Why a sweep can't be used (nil = usable).
    private func hardwareRefusal(_ m: PositionMeasurement, what: String) -> String? {
        let failed = Set(m.quality.issues.filter { $0.severity == .fail }.map(\.code))
        if failed.contains(.clipping) { return "The sweep of \(what) clipped the input. Lower the level or the input gain and measure again." }
        if failed.contains(.sweepNotFound) { return "The sweep wasn't found in the recording of \(what). Check that it is switched on and connected." }
        return nil
    }

    private func hardwareSweep(_ what: String, status: String) async -> PositionMeasurement? {
        guard !busy else { return nil }
        guard hasSharedSubwoofer, canStartMeasuring else {
            error = ErrorMapper.map(levelRefusal ?? setupProblems.first ?? .levelNotChecked)
            return nil
        }
        do {
            let m = try await sweepOnce(channels: hardwareSweepChannels, status: status)
            error = nil
            hardwareProblem = hardwareRefusal(m, what: what)
            return hardwareProblem == nil ? m : nil
        } catch {
            self.error = ErrorMapper.map(error, context: "Subwoofer setup")
            return nil
        }
    }

    /// Explicit user action: sweep the main speakers with the subwoofer switched off.
    public func measureHardwareMains() async {
        guard let m = await hardwareSweep("the main speakers", status: "Measuring the main speakers alone…") else { return }
        hardwareMains = m
        hardwareCheck = nil
        refreshHardwareAdvice()
    }

    /// Explicit user action: sweep the subwoofer with the main speakers switched off and its low-pass fully open.
    public func measureHardwareSubwoofer() async {
        guard let m = await hardwareSweep("the subwoofer", status: "Measuring the subwoofer alone…") else { return }
        hardwareSubwoofer = m
        hardwareCheck = nil
        refreshHardwareAdvice()
    }

    /// Works out the advice from the two sweeps (after either is measured, and when the low-pass slope changes).
    func refreshHardwareAdvice() {
        hardwareCheck = nil
        guard let r = hardwareResponses, let target = effectiveTarget else { hardwareAdvice = nil; return }
        do {
            hardwareAdvice = try SubwooferHardwareAdvisor.advise(mains: r.mains, sub: r.sub, target: { target.response(on: $0) },
                                                               options: hardwareOptions)
            hardwareProblem = nil
        } catch {
            hardwareAdvice = nil
            hardwareProblem = "No advice: \((error as? SubwooferHardwareAdvisor.AdviceError)?.description ?? "\(error)")."
        }
    }

    /// Explicit user action: sweep mains and subwoofer together with the controls set, and read back where they are.
    public func checkHardwareSettings() async {
        guard let advice = hardwareAdvice, let r = hardwareResponses else { return }
        guard let m = await hardwareSweep("the main speakers and subwoofer together", status: "Checking the subwoofer's settings…") else { return }
        do {
            let reading = try SubwooferHardwareAdvisor.identify(mains: r.mains, sub: r.sub, combined: m.response, options: hardwareOptions)
            hardwareCheck = Self.hardwareCheck(reading: reading, advice: advice, measured: m.response)
        } catch {
            hardwareProblem = "The check sweep doesn't cover the bass."
        }
    }

    static func hardwareCheck(reading: SubwooferHardwareAdvisor.Reading, advice: SubwooferHardwareAdvisor.Advice,
                              measured: FrequencyResponse) -> WizardHardwareCheck {
        let want = advice.setting, got = reading.setting
        let gainOff = got.gainDB - want.gainDB, lpOff = got.lowPassHz - want.lowPassHz
        let flipped = advice.polarityKnown && reading.polarityKnown && got.inverted != want.inverted
        var todo: [String] = []
        if reading.residualDB > WizardHardwareCheck.maxResidualDB {
            todo.append(String(format: "This sweep doesn't look like the two earlier ones added together (%.1f dB apart): is everything switched on, and the mic where it was? Otherwise measure the main speakers and the subwoofer again.", reading.residualDB))
        } else {
            if flipped { todo.append("Flip the subwoofer's phase switch (to \(want.inverted ? "180°" : "0°")).") }
            if abs(gainOff) > WizardHardwareCheck.gainToleranceDB {
                todo.append(String(format: "Turn the subwoofer's volume %@ by about %.0f dB.", gainOff > 0 ? "down" : "up", abs(gainOff).rounded()))
            }
            if abs(lpOff) > max(10, WizardHardwareCheck.lowPassTolerance * want.lowPassHz) {
                todo.append(String(format: "Turn its low-pass %@: it reads about %.0f Hz, the advice is %.0f Hz.", lpOff > 0 ? "down" : "up", got.lowPassHz, want.lowPassHz))
            }
        }
        let on = advice.target.frequencies
        let c = measured.resampled(to: on)?.magnitudeDB ?? advice.predicted.magnitudeDB
        let err = (zip(c, advice.target.magnitudeDB).map { ($0 - $1) * ($0 - $1) }.reduce(0, +) / Double(max(1, on.count))).squareRoot()
        return WizardHardwareCheck(reading: reading, gainOffDB: gainOff, lowPassOffHz: lpOff, polarityWrong: flipped,
                                   measured: FrequencyResponse(frequencies: on, magnitudeDB: c), errorDB: err, instructions: todo)
    }

    /// The advice as lines to act on.
    public var hardwareAdviceLines: [String] {
        guard let a = hardwareAdvice else { return [] }
        let s = a.setting
        let volume = abs(s.gainDB) < 0.75 ? "leave it where it is"
            : String(format: "turn it %@ about %.0f dB from where it is", s.gainDB < 0 ? "down" : "up", abs(s.gainDB).rounded())
        return [String(format: "Low-pass (crossover) knob: about %.0f Hz", s.lowPassHz),
                "Volume: \(volume)",
                "Phase switch: " + (a.polarityKnown ? (s.inverted ? "180°" : "0°") : "try 0° and 180°, keep the one with more bass")]
    }

    /// "Predicted: within 2.1 dB of the target from 28 Hz to 300 Hz (5.4 dB as it is now)."
    public var hardwareAdviceSummary: String? {
        guard let a = hardwareAdvice else { return nil }
        return String(format: "Predicted: within %.1f dB RMS of the target over %@ (%.1f dB with the low-pass open and the volume as it is).",
                      a.errorDB, Fmt.range(a.band), a.currentErrorDB)
    }

    /// One line for the saved profile's notes (nil without advice).
    var hardwareSubwooferNote: String? {
        guard hasSharedSubwoofer, let a = hardwareAdvice else { return nil }
        var s = String(format: "Subwoofer on the main outputs, set by hand: advised low-pass %.0f Hz, volume %+.0f dB", a.setting.lowPassHz, a.setting.gainDB.rounded())
        if a.polarityKnown { s += ", phase \(a.setting.inverted ? "180°" : "0°")" }
        if let c = hardwareCheck {
            s += c.matches ? "; the check sweep agreed" : String(format: "; the last check read %.0f Hz, %+.0f dB", c.reading.setting.lowPassHz, c.reading.setting.gainDB.rounded())
        }
        return s + "."
    }

    /// What to do for each of the step's three sweeps.
    public static let hardwareInstructions = (
        mains: "Switch the subwoofer off (or unplug its input). Mic at the centre of the listening position.",
        subwoofer: "Switch the main speakers off (or unplug them) and the subwoofer on. Turn its low-pass (crossover) knob as high as it goes, or to LFE/bypass, set its phase switch to 0° and leave its volume where you normally have it.",
        check: "Set the subwoofer as advised, switch everything on and check. Dial markings are rough: the check reads back where the controls really are.")

    /// The step's plot: the main speakers, the subwoofer as advised, the target, the predicted sum and (after a check)
    /// the measured one, with the target's mean over the band at 0 dB.
    public var hardwarePlot: PlotModel? {
        guard let a = hardwareAdvice, let r = hardwareResponses, let mains = r.mains.resampled(to: a.predicted.frequencies) else { return nil }
        let ref = a.target.magnitudeDB.reduce(0, +) / Double(max(1, a.target.magnitudeDB.count))
        func flat(_ x: FrequencyResponse) -> FrequencyResponse { FrequencyResponse(frequencies: x.frequencies, magnitudeDB: x.magnitudeDB).offset(by: -ref) }
        var traces = [PlotTrace(label: "Main speakers", role: .measurement, response: flat(mains)),
                      PlotTrace(label: "Subwoofer (as advised)", role: .reference, response: flat(a.subBranch)),
                      PlotTrace(label: "Target", role: .target, response: flat(a.target)),
                      PlotTrace(label: "Together (predicted)", role: .predicted, response: flat(a.predicted))]
        if let c = hardwareCheck { traces.append(PlotTrace(label: "Together (measured)", role: .verification, response: flat(c.measured))) }
        return PlotModel(traces: traces, dbRange: -24...12)
    }
}

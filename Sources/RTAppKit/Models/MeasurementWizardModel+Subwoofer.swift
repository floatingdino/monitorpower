import Foundation
import RTCore
import RTCurves
import RTFit
import RTMeasure
import RTProfile

// SB10: the wizard's Subwoofer step (docs/subwoofers.md). After the main speakers are measured and fitted, the sub is
// swept on its own at the reference spot; from the two the step works out the sub's EQ, level, delay and polarity and
// saves them, with the crossover, as the profile's bass management.
//
// What is aligned is what will play: the main speakers through their fitted EQ (preamp and level trims included) and
// the sub through its own EQ, both taken relative to the target, so the sub's level continues the target across the
// crossover instead of matching two raw measurements.

/// What the Subwoofer step worked out.
public struct WizardSubwooferSetup: Sendable {
    /// The sub's own correction (neutral when the EQ is off or couldn't be fitted).
    public var eq: EQSettings
    /// The fit behind `eq` (nil when there is none).
    public var eqFit: FitResult?
    /// Sub level relative to the corrected mains, dB.
    public var levelDB: Double
    /// Delay and polarity (nil = level only: the measurements share no time base).
    public var alignment: SubwooferAlignment?
    /// Why only the level was set (nil when `alignment` is present).
    public var levelOnlyReason: String?
    /// Things to check before saving.
    public var warnings: [String]
    /// The corrected main speakers through the crossover's high-pass, dB.
    public var mainsBranch: FrequencyResponse
    /// The corrected sub through the low-pass at `levelDB`, dB.
    public var subBranch: FrequencyResponse
    /// Predicted mains + sub with delay and polarity applied (nil for level only), dB.
    public var predictedSum: FrequencyResponse?
    /// The target on `mainsBranch`'s frequencies, level-aligned to the corrected mains.
    public var target: FrequencyResponse?

    public var subDelayMS: Double { alignment?.subDelayMS ?? 0 }
    public var mainsDelayMS: Double { alignment?.mainsDelayMS ?? 0 }
    public var inverted: Bool { alignment?.inverted ?? false }
    public var isLevelOnly: Bool { alignment == nil }

    /// "sub delayed 1.20 ms" / "main speakers delayed 0.80 ms (the sub is farther away)" / "no delay".
    public var delayText: String {
        guard let a = alignment else { return "not set (no timing reference)" }
        if a.subDelayMS > 0 { return String(format: "sub delayed %.2f ms", a.subDelayMS) }
        if a.mainsDelayMS > 0 { return String(format: "main speakers delayed %.2f ms (the sub is farther away)", a.mainsDelayMS) }
        return "no delay"
    }

    /// One line for the profile's notes.
    public var summary: String {
        var s = "level \(Fmt.db(levelDB))"
        if alignment != nil { s += ", \(delayText), polarity \(inverted ? "inverted" : "normal")" } else { s += " (level only)" }
        if !eq.filters.isEmpty { s += ", sub EQ \(eq.filters.count) filters" }
        return s
    }
}

public enum WizardSubwoofer {
    /// One main speaker (or all of them, measured together) as it will play.
    struct Main: Sendable {
        var measurement: PositionMeasurement
        var eq: EQSettings
        /// Delay the saved profile gives this channel on top (arrival alignment), ms.
        var delayMS: Double
    }

    struct Input: Sendable {
        var mains: [Main]
        var sub: PositionMeasurement
        var subOutputChannel: Int
        var sampleRate: Double
        var crossover: Crossover
        var highPassMains: Bool
        var target: TargetCurve?
        var fitEQ: Bool
        var maxBoostDB: Double
        /// The mains are a moving-mic average: magnitude only.
        var movingMic: Bool
    }

    enum Outcome: Sendable {
        case setup(WizardSubwooferSetup)
        case problem(String)
    }

    /// Filters of the sub's own EQ at most.
    static let maxEQFilters = 5
    /// Boost limit of the sub's EQ, dB (a sub runs out of excursion long before a main speaker does).
    static let maxEQBoostDB = 3.0

    static func compute(_ i: Input) -> Outcome {
        let failed = Set(i.sub.quality.issues.filter { $0.severity == .fail }.map(\.code))
        if failed.contains(.clipping) {
            return .problem("The subwoofer's sweep clipped the input. Turn the subwoofer (or the input gain) down and measure it again.")
        }
        if failed.contains(.sweepNotFound) {
            return .problem("The sweep wasn't found in the recording. Check that the subwoofer is switched on and connected to output \(i.subOutputChannel + 1).")
        }
        let fc = i.crossover.frequency, fs = i.sampleRate
        var warnings: [String] = []

        // The sub's own EQ: its response up to an octave above the crossover, to the target.
        var eq = EQSettings(), eqFit: FitResult?
        if i.fitEQ, let target = i.target {
            let usable = i.sub.quality.usableRange
            let lo = max(20, usable?.lowerBound ?? 20), hi = min(2 * fc, usable?.upperBound ?? 2 * fc)
            if hi >= lo * 1.5 {
                var cfg = WizardAnalysis.fitConfig(preset: .room, maxFilters: maxEQFilters, maxBoostDB: min(i.maxBoostDB, maxEQBoostDB),
                                                   sampleRate: fs, usableRange: nil, clampToUsable: false)
                cfg.fmin = lo; cfg.fmax = hi
                let fit = PEQFitter.fit(measurement: i.sub.response, target: target.response(on: i.sub.response.frequencies), config: cfg)
                eq = EQSettings(preampDB: fit.preampDB, filters: fit.filters)
                eqFit = fit
            } else {
                warnings.append("The subwoofer's EQ was left out: its measurement is trustworthy over too little of \(Fmt.range(20...(2 * fc))).")
            }
        }

        // Everything on one grid, from the lowest frequency all measurements have to well above the crossover.
        let all = i.mains.map(\.measurement.response) + [i.sub.response]
        let lo = max(10, all.compactMap(\.frequencies.first).max() ?? 20)
        let hi = min(20 * fc, all.compactMap(\.frequencies.last).min() ?? 20_000)
        guard !i.mains.isEmpty, hi > lo * 2 else { return .problem("The measurements don't cover the crossover region.") }
        let grid = FrequencyGrid.logSpaced(fmin: lo, fmax: hi, pointsPerOctave: 48)
        let targetDB = i.target?.response(on: grid).magnitudeDB ?? [Double](repeating: 0, count: grid.count)

        // A shared time base needs every sweep's phase and its arrival against the loopback.
        let arrivals = i.mains.map { m in m.measurement.acousticDelaySamples.map { Double($0) / fs + m.delayMS / 1000 } }
        let subArrival = i.sub.acousticDelaySamples.map { Double($0) / fs }
        let timed = !i.movingMic && subArrival != nil && i.sub.response.phaseDeg != nil
            && arrivals.allSatisfy { $0 != nil } && i.mains.allSatisfy { $0.measurement.response.phaseDeg != nil }
        // Times are taken from the earliest main speaker, so the phases stay smooth enough to interpolate.
        let t0 = arrivals.compactMap { $0 }.min() ?? 0

        func corrected(_ m: PositionMeasurement, eq: EQSettings, arrival: Double?) -> [Complex] {
            let r = m.response.resampled(to: grid)!
            return grid.indices.map { k in
                let a = pow(10, r.magnitudeDB[k] / 20)
                let h = FilterCascade.complexResponse(filters: eq.filters, preampDB: eq.preampDB, at: grid[k], sampleRate: fs)
                guard timed, let arrival else { return Complex(re: a * h.magnitude, im: 0) }   // magnitudes only
                let p = ((r.phaseDeg?[k] ?? 0) - 360 * grid[k] * (arrival - t0)) * .pi / 180
                return Complex(re: a * cos(p), im: a * sin(p)) * h
            }
        }
        // Without timing the speakers' magnitudes are added: in the bass, at the listening position, they play in phase.
        var mains = [Complex](repeating: Complex(re: 0, im: 0), count: grid.count)
        for (n, m) in i.mains.enumerated() {
            let c = corrected(m.measurement, eq: m.eq, arrival: arrivals[n])
            for k in grid.indices { mains[k] = mains[k] + c[k] }
        }
        let sub = corrected(i.sub, eq: eq, arrival: subArrival)

        func relativeToTarget(_ c: [Complex]) -> FrequencyResponse {
            FrequencyResponse(frequencies: grid, magnitudeDB: grid.indices.map { 20 * log10(max(1e-12, c[$0].magnitude)) - targetDB[$0] },
                              phaseDeg: timed ? c.map { $0.phase * 180 / .pi } : nil)
        }
        let mainsRel = relativeToTarget(mains), subRel = relativeToTarget(sub)

        var alignment: SubwooferAlignment?, reason: String?
        var level = SubwooferAlignment.matchedLevel(mains: mainsRel, sub: subRel, crossover: i.crossover, levelRange: Subwoofer.levelRange)
        if timed {
            do {
                let a = try SubwooferAlignment.solve(mains: mainsRel, sub: subRel, options: .init(
                    crossover: i.crossover, highPassMains: i.highPassMains, levelRange: Subwoofer.levelRange, sampleRate: fs))
                alignment = a
                level = (level.raw, a.levelDB)
                warnings += a.warnings.map { $0.prefix(1).uppercased() + $0.dropFirst() + "." }
            } catch {
                reason = "Only the level was set: \((error as? SubwooferAlignment.SolveError)?.description ?? "\(error)")."
            }
        } else if i.movingMic {
            reason = "Only the level was set: a moving-mic measurement of the main speakers has no timing. Delay stays 0 ms and polarity normal."
        } else {
            reason = "Only the level was set: without the loopback timing reference the delay between the main speakers and the sub can't be measured. Delay stays 0 ms and polarity normal."
        }
        if alignment == nil, level.raw != level.clamped {
            warnings.append(String(format: "The sub needs %+.1f dB, beyond its %+.0f…%+.0f dB range: adjust the sub's own gain knob.",
                                   level.raw, Subwoofer.levelRange.lowerBound, Subwoofer.levelRange.upperBound))
        }
        if let f = eqFit { warnings += f.warnings }

        // Curves for the plot, absolute dB.
        let x = i.crossover
        let mainsBranch = FrequencyResponse(frequencies: grid, magnitudeDB: grid.indices.map { k in
            20 * log10(max(1e-12, mains[k].magnitude * (i.highPassMains ? x.complexResponse(highPass: true, at: grid[k], sampleRate: fs).magnitude : 1)))
        })
        let subBranch = FrequencyResponse(frequencies: grid, magnitudeDB: grid.indices.map { k in
            20 * log10(max(1e-12, sub[k].magnitude * x.complexResponse(highPass: false, at: grid[k], sampleRate: fs).magnitude)) + level.clamped
        })
        // The target sits where the corrected mains do, two to three octaves above the crossover.
        let band = (2 * fc)...min(8 * fc, hi)
        let targetCurve: FrequencyResponse? = i.target.map { _ in
            FrequencyResponse(frequencies: grid, magnitudeDB: targetDB).offset(by: mainsRel.meanLevel(in: band) ?? 0)
        }
        let sum = alignment.map { a -> FrequencyResponse in
            let f = a.predictedSum.frequencies
            let t = i.target?.response(on: f).magnitudeDB ?? [Double](repeating: 0, count: f.count)
            return FrequencyResponse(frequencies: f, magnitudeDB: zip(a.predictedSum.magnitudeDB, t).map(+))
        }
        return .setup(WizardSubwooferSetup(eq: eq, eqFit: eqFit, levelDB: level.clamped, alignment: alignment, levelOnlyReason: reason,
                                           warnings: warnings, mainsBranch: mainsBranch, subBranch: subBranch, predictedSum: sum,
                                           target: targetCurve))
    }
}

extension MeasurementWizardModel {
    /// A subwoofer output is chosen in Setup, so the run has a Subwoofer step.
    public var hasSubwoofer: Bool { subwooferChannel != nil }

    /// The crossover the profile will be saved with.
    public var crossover: Crossover { Crossover(frequency: crossoverFrequency, slope: crossoverSlope) }

    /// Output channels of the main speakers as measured (the loopback output is not one of them).
    var mainSpeakerChannels: Set<Int> {
        isLeftRight ? [leftSpeakerChannel, rightSpeakerChannel] : outputChannels.subtracting(loopbackOutputChannel.map { [$0] } ?? [])
    }

    /// The sub's delay and polarity can be measured: sweeps (not a moving mic), a loopback input and the output that
    /// feeds it.
    public var subwooferHasTimingReference: Bool { !isMovingMic && loopbackChannel != nil && loopbackOutputChannel != nil }

    /// What is missing for `subwooferHasTimingReference`, in plain language (nil when nothing is).
    public var subwooferTimingNote: String? {
        guard hasSubwoofer, !subwooferHasTimingReference else { return nil }
        if isMovingMic {
            return "A moving-mic measurement has no timing: only the subwoofer's level and EQ will be set. Measure with sweeps to also set its delay and polarity."
        }
        return "No loopback timing reference: only the subwoofer's level and EQ will be set. To also set its delay and polarity, "
            + "connect a spare output to a spare input with a cable and choose them as Loopback output and Loopback reference."
    }

    /// Output channels of the subwoofer's sweep: the sub and, for the timing reference, the loopback output.
    public var subwooferSweepChannels: [Int]? {
        subwooferChannel.map { Array(Set([$0] + (loopbackOutputChannel.map { [$0] } ?? []))).sorted() }
    }

    /// The spot the sub is measured at and aligned from: the centre (1) when measured, else the first one measured.
    public var subwooferReferenceSpot: Int { (takes.first { $0.spot == 1 } ?? takes.first)?.spot ?? 1 }

    /// What to do before pressing Measure subwoofer.
    public var subwooferInstruction: String {
        let spot = isMovingMic || positions == 1 ? "the centre of the listening position"
            : "\(spotLabel(subwooferReferenceSpot).lowercased()), where you measured the main speakers"
        return "Put the mic back at \(spot), pointing the same way as before. One sweep then plays on the subwoofer alone "
            + "(output \((subwooferChannel ?? 0) + 1)), full range, at the level you checked (\(Fmt.dbfs(levelDBFS))). "
            + "Leave the subwoofer's own volume where you normally have it, set its phase switch to 0° and turn its own "
            + "low-pass (crossover) knob as high as it goes, or to LFE/bypass: Roomtone does the crossover."
    }

    /// Setup problems of the subwoofer's output (empty without one).
    func subwooferSetupProblems(output o: DeviceSummary) -> [WizardRefusal] {
        guard let s = subwooferChannel else { return [] }
        var out: [WizardRefusal] = []
        if s < 0 || s >= o.outputChannels {
            out.append(.channelOutOfRange("Subwoofer output \(s + 1) doesn't exist on \(o.name)."))
        }
        if mainSpeakerChannels.contains(s) {
            out.append(.channelOutOfRange("The subwoofer must be on a different output from the main speakers."))
        }
        if let l = loopbackOutputChannel {
            if l == s { out.append(.channelOutOfRange("The loopback output must differ from the subwoofer's output.")) }
            // Left/right mode checks the loopback output's range itself.
            if !isLeftRight, l < 0 || l >= o.outputChannels {
                out.append(.channelOutOfRange("Loopback output \(l + 1) doesn't exist on \(o.name)."))
            }
        }
        return out
    }

    /// Forgets the subwoofer's measurement and everything derived from it.
    func clearSubwoofer() {
        subwooferGeneration += 1
        subwooferRefresh = nil
        subwooferMeasurement = nil; subwooferSetup = nil; subwooferProblem = nil
    }

    /// A crossover or EQ option changed: the saved profile no longer matches, and the setup is worked out again.
    func subwooferSettingsChanged() {
        guard subwooferMeasurement != nil else { return }
        savedProfile = nil
        startSubwooferRefresh()
    }

    /// Works out `subwooferSetup` from the sub's measurement, the main speakers' reference spot and their fit. Runs
    /// after the sub is measured, after every fit and when a crossover option changes. Returns once the result for the
    /// newest settings is in place, also when they change while it waits.
    public func refreshSubwoofer() async {
        startSubwooferRefresh()
        while let refresh = subwooferRefresh { await refresh.value }
    }

    /// `subwooferSetup` doesn't match the current settings yet: the newest refresh is still running.
    public var isRefreshingSubwoofer: Bool { subwooferRefresh != nil }

    /// Starts working out `subwooferSetup` for the settings as they are now, superseding any refresh still running.
    /// Synchronous up to the computation, so refreshes are ordered as the changes were made.
    func startSubwooferRefresh() {
        subwooferGeneration += 1
        let generation = subwooferGeneration
        guard let channel = subwooferChannel, let sub = subwooferMeasurement, let fit,
              let take = takes.first(where: { $0.spot == 1 }) ?? takes.first else {
            subwooferRefresh = nil
            subwooferSetup = nil
            return
        }
        var mains: [WizardSubwoofer.Main]
        if let st = stereoFit, let right = take.right {
            let arrival = appliesArrivalAlignment ? arrivalAlignment : nil
            mains = [.init(measurement: take.left, eq: EQSettings(preampDB: st.leftPreampDB, filters: st.left.filters),
                           delayMS: arrival?.channel == .left ? arrival?.delayMS ?? 0 : 0),
                     .init(measurement: right, eq: EQSettings(preampDB: st.rightPreampDB, filters: st.right.filters),
                           delayMS: arrival?.channel == .right ? arrival?.delayMS ?? 0 : 0)]
        } else {
            mains = [.init(measurement: take.left, eq: EQSettings(preampDB: fit.preampDB, filters: fit.filters), delayMS: 0)]
        }
        let input = WizardSubwoofer.Input(mains: mains, sub: sub, subOutputChannel: channel, sampleRate: take.sampleRate,
                                          crossover: crossover, highPassMains: highPassMains, target: fitTarget ?? effectiveTarget,
                                          fitEQ: subwooferEQEnabled, maxBoostDB: maxBoostDB, movingMic: isMovingMic)
        let compute = subwooferCompute
        subwooferRefresh = Task {
            let outcome = await Task.detached(priority: .userInitiated) { await compute(input) }.value
            guard generation == subwooferGeneration else { return }   // superseded by a newer change
            subwooferRefresh = nil
            switch outcome {
            case .setup(let s): subwooferSetup = s; subwooferProblem = nil
            case .problem(let p): subwooferSetup = nil; subwooferProblem = p
            }
        }
    }

    /// The bass management the profile is saved with (nil until the sub is measured and usable).
    public var subwooferBassManagement: BassManagement? {
        guard let channel = subwooferChannel, let s = subwooferSetup else { return nil }
        return BassManagement(crossover: crossover, highPassMains: highPassMains, subwoofers: [
            Subwoofer(outputChannel: channel, eq: s.eq, levelDB: s.levelDB, delayMS: s.subDelayMS, inverted: s.inverted)])
    }

    /// The Subwoofer step's plot: the corrected mains and sub through the crossover, their predicted sum and the
    /// target, with the corrected mains' level two to three octaves above the crossover at 0 dB.
    public var subwooferPlot: PlotModel? {
        guard let s = subwooferSetup else { return nil }
        let fc = crossover.frequency
        let ref = s.mainsBranch.meanLevel(in: (2 * fc)...(8 * fc)) ?? 0
        var traces = [PlotTrace(label: "Main speakers", role: .measurement, response: s.mainsBranch.offset(by: -ref)),
                      PlotTrace(label: "Subwoofer", role: .reference, response: s.subBranch.offset(by: -ref))]
        if let t = s.target { traces.append(PlotTrace(label: "Target", role: .target, response: t.offset(by: -ref))) }
        if let p = s.predictedSum { traces.append(PlotTrace(label: "Together (predicted)", role: .predicted, response: p.offset(by: -ref))) }
        return PlotModel(traces: traces, dbRange: -24...12)
    }
}

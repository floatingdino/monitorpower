import Foundation
import MPCore
import MPCurves
import MPFit
import MPMeasure
import MPProfile

/// Result of one level-check burst.
public struct LevelReading: Equatable, Sendable {
    public enum Verdict: String, Sendable {
        /// Input at or near full scale: blocked.
        case clipping
        /// Nothing above the noise: blocked.
        case noSignal
        /// Weak, usable with a warning.
        case low
        case good
        /// Close to clipping, usable with a warning.
        case hot
    }

    /// Output level the burst was played at (peak dBFS).
    public var levelDBFS: Double
    /// Input peak / RMS on the measurement channel (sine-referenced dBFS).
    public var peakDBFS: Double
    public var rmsDBFS: Double
    /// Loopback channel peak, when one was recorded.
    public var loopbackPeakDBFS: Double?
    public var verdict: Verdict

    public var allowsProceed: Bool { verdict == .good || verdict == .low || verdict == .hot }

    public var message: String {
        switch verdict {
        case .clipping: return "Clipping — the input is overloaded. Lower the level or the interface's input gain."
        case .noSignal: return "No signal detected on this input. Check the mic cable, phantom power (48 V) and channel."
        case .low: return "Low level — usable, but the bass may be noisy. Raise the level or the mic gain if you can."
        case .good: return "Good level."
        case .hot: return "Very close to clipping — consider lowering the input gain a little."
        }
    }

    // Thresholds (input peak, dBFS).
    public static let clipDBFS = -1.0
    public static let hotDBFS = -6.0
    public static let lowDBFS = -40.0
    public static let noSignalDBFS = -60.0

    public static func evaluate(recording: [Float], loopback: [Float]? = nil, levelDBFS: Double) -> LevelReading {
        func stats(_ x: [Float]) -> (peak: Double, rms: Double, clipped: Bool) {
            var peak: Float = 0, sum: Double = 0, clipped = false
            for v in x {
                let a = abs(v)
                if a > peak { peak = a }
                if a >= 0.999 { clipped = true }
                sum += Double(v) * Double(v)
            }
            let rms = x.isEmpty ? 0 : (sum / Double(x.count)).squareRoot()
            return (20 * log10(max(Double(peak), 1e-12)), 20 * log10(max(rms * 2.0.squareRoot(), 1e-12)), clipped)
        }
        let m = stats(recording)
        let lb = loopback.map(stats)
        let verdict: Verdict
        if m.clipped || m.peak >= clipDBFS || (lb.map { $0.clipped || $0.peak >= clipDBFS } ?? false) { verdict = .clipping }
        else if m.peak < noSignalDBFS { verdict = .noSignal }
        else if m.peak < lowDBFS { verdict = .low }
        else if m.peak >= hotDBFS { verdict = .hot }
        else { verdict = .good }
        return LevelReading(levelDBFS: levelDBFS, peakDBFS: m.peak, rmsDBFS: m.rms, loopbackPeakDBFS: lb?.peak, verdict: verdict)
    }
}

/// One analysed sweep at one microphone position.
public struct PositionMeasurement: Sendable {
    /// Response with the mic calibration applied (if any).
    public var response: FrequencyResponse
    public var uncalibrated: FrequencyResponse
    public var quality: QualityReport
    public var latencySamples: Int
    /// Delay of the mic vs the loopback reference (acoustic path), when a loopback channel was recorded.
    public var acousticDelaySamples: Int?
    public var appliedGainDB: Double
    public var cleanIO: Bool
}

/// One measured microphone spot (T34): its number on the position map and the sweep of each speaker.
public struct PositionTake: Sendable {
    /// Spot number on the map (1 = centre).
    public var spot: Int
    /// The measurement (together mode), or the left speaker's (left/right mode).
    public var left: PositionMeasurement
    /// The right speaker's measurement (left/right mode only).
    public var right: PositionMeasurement?
    public var sampleRate: Double

    public init(spot: Int, left: PositionMeasurement, right: PositionMeasurement? = nil, sampleRate: Double) {
        self.spot = spot; self.left = left; self.right = right; self.sampleRate = sampleRate
    }
}

/// How a spot is drawn on the position map (T34).
public enum SpotState: String, Sendable {
    /// Not measured yet.
    case pending
    /// The spot to measure next (highlighted).
    case next
    /// Measured and consistent with the others.
    case measured
    /// Measured, but its treble differs from the others by more than 6 dB.
    case flagged
    /// Dropped by the user (skipped; can be measured again).
    case dropped
}

/// The combined (averaged) measurement and its verdict in plain language.
public struct MeasurementOutcome: Sendable {
    public var response: FrequencyResponse
    public var positions: [PositionMeasurement]
    /// Worst verdict over positions.
    public var verdict: QualityVerdict
    /// Intersection of the positions' usable ranges.
    public var usableRange: ClosedRange<Double>?
    /// Why a correction can't be fitted (nil = usable).
    public var refusalReason: String?
    public var sampleRate: Double
    /// Sweep length and repeats the positions were measured with (set by the wizard, T23).
    public var sweep: SweepSettings?
    /// T38: set when this is a moving-mic average (then `positions` holds the single capture and `sweep` is unused).
    public var movingMic: MovingMicSummary?

    public var isUsable: Bool { refusalReason == nil }

    /// One-line verdict.
    public var headline: String {
        if let r = refusalReason { return "Not usable — \(r)" }
        switch verdict {
        case .pass: return "Good measurement."
        case .warn: return "Usable, with caveats."
        case .fail: return "Usable only in part."
        }
    }

    /// Bullet points explaining the verdict.
    public var details: [String] { WizardAnalysis.describe(self) }
}

/// Outcome of the verification sweep through the correction.
public struct VerificationOutcome: Sendable {
    public struct Band: Sendable, Equatable {
        public var centerFrequency: Double
        public var maxAbsDB: Double
        public var rmsDB: Double
        /// False only for an assessed band out of tolerance.
        public var pass: Bool
        /// False when the octave lies outside the verification measurement's usable range (T23): listed, not judged.
        public var assessed: Bool = true
        /// T32: the region the fitter deliberately left alone that covers (most of) this octave. Such an octave
        /// is listed as "left alone by design" with the region's reason and never fails; nil = judged.
        public var leftAlone: FitRegion? = nil

        /// True when the octave counts towards pass/fail.
        public var isJudged: Bool { assessed && leftAlone == nil }
    }
    public var response: FrequencyResponse
    public var band: ClosedRange<Double>
    public var toleranceDB: Double
    public var bands: [Band]
    /// Full-band figures (including regions left alone by design).
    public var rmsDB: Double
    public var maxAbsDB: Double
    public var maxAbsFrequency: Double
    /// RMS difference between the verified and the predicted response over `band`.
    public var predictionRMSDB: Double?
    public var quality: QualityVerdict
    /// T32: regions the fitter left alone (from the fit), excluded from pass/fail.
    public var regions: [FitRegion] = []
    /// T32: error over the correctable band only (`band` minus `regions`).
    public var correctable: ErrorStats? = nil

    /// Pass when every judged octave (assessed, not left alone by design) is within tolerance.
    public var pass: Bool { bands.contains(where: \.isJudged) && bands.filter(\.isJudged).allSatisfy(\.pass) }
    /// Octave centres outside the usable range (not judged).
    public var notAssessedBands: [Double] { bands.filter { !$0.assessed }.map(\.centerFrequency) }
    /// Octave centres left alone by design (not judged).
    public var leftAloneBands: [Double] { bands.filter { $0.assessed && $0.leftAlone != nil }.map(\.centerFrequency) }
    public var headline: String {
        var notes: [String] = []
        if !leftAloneBands.isEmpty { notes.append("\(leftAloneBands.count) left alone by design") }
        if !notAssessedBands.isEmpty { notes.append("\(notAssessedBands.count) too noisy to assess") }
        let suffix = notes.isEmpty ? "" : " (" + notes.joined(separator: ", ") + ")"
        let tol = Fmt.db(toleranceDB, decimals: 0, unit: "").replacingOccurrences(of: "+", with: "")
        let word = regions.isEmpty ? "assessed" : "corrected"
        return pass ? "Pass — within ±\(tol) dB of the target in every \(word) octave\(suffix)."
             : "Fail — \(bands.filter { $0.isJudged && !$0.pass }.count) octave band(s) deviate more than ±\(tol) dB\(suffix)."
    }
}

/// User-facing fit options (mapped onto `FitConfig`).
public enum FitPreset: String, CaseIterable, Identifiable, Sendable {
    case room, headphone
    public var id: String { rawValue }
    public var displayName: String { self == .room ? "Speakers in a room" : "Headphones" }
    public var base: FitConfig { self == .room ? .room : .headphone }
    public static func `for`(_ category: TargetCategory) -> FitPreset {
        switch category {
        case .headphoneOverEar, .headphoneInEar: return .headphone
        default: return .room
        }
    }
}

/// Sweep length + repeats the wizard can offer, e.g. from the analyser's recommendation (T23).
public struct SweepSettings: Equatable, Sendable {
    public var duration: Double
    public var repeats: Int
    public init(duration: Double, repeats: Int) { self.duration = duration; self.repeats = repeats }
    /// Sweep energy relative to one 1 s sweep (duration × repeats).
    public var energy: Double { duration * Double(repeats) }
    /// "20 s" or "3 × 12 s".
    public var label: String {
        let d = duration == duration.rounded() ? "\(Int(duration)) s" : String(format: "%.1f s", duration)
        return repeats > 1 ? "\(repeats) × \(d)" : d
    }
}

/// Pure measurement → fit → verify helpers used by the wizard (no I/O, no state).
public enum WizardAnalysis {
    /// Sweep lengths the wizard offers, seconds (T23: up to 30 s).
    public static let sweepDurations: [Double] = [3, 6, 12, 20, 30]
    /// Repeats the wizard offers (synchronously averaged).
    public static let sweepRepeatRange: ClosedRange<Int> = 1...8
    /// Silences of the wizard's measurement sweep (see ``sweepConfig(sampleRate:levelDBFS:duration:repeats:)``), seconds.
    static let leadSeconds = 0.5, trailSeconds = 1.0, gapSeconds = 1.0, sessionTailSeconds = 0.5

    /// Playback (+ capture tail) time of one sweep pass, seconds — the layout `LogSweep` uses (including its
    /// synchronised-sweep length adjustment), without generating the signal.
    public static func passSeconds(duration: Double, repeats: Int, sampleRate: Double = 48_000) -> Double {
        let f1 = 20.0, f2 = min(22_000, sampleRate / 2 * 0.95), ln = log(f2 / f1)
        let actual = max(1, (f1 * duration / ln).rounded()) / f1 * ln
        return leadSeconds + Double(repeats) * actual + Double(max(repeats - 1, 0)) * gapSeconds + trailSeconds + sessionTailSeconds
    }

    /// The cheapest offered setting (least playback time, then fewest repeats) whose energy reaches
    /// `requiredEnergy` (duration × repeats); the largest offered setting when none does.
    public static func cheapestSettings(reaching requiredEnergy: Double) -> (settings: SweepSettings, reaches: Bool) {
        var best: SweepSettings?
        for d in sweepDurations {
            for r in sweepRepeatRange where d * Double(r) >= requiredEnergy - 1e-9 {
                let s = SweepSettings(duration: d, repeats: r)
                if let b = best {
                    let tb = passSeconds(duration: b.duration, repeats: b.repeats), ts = passSeconds(duration: d, repeats: r)
                    if ts < tb - 1e-9 || (abs(ts - tb) < 1e-9 && r < b.repeats) { best = s }
                } else { best = s }
            }
        }
        if let best { return (best, true) }
        return (SweepSettings(duration: sweepDurations.last!, repeats: sweepRepeatRange.upperBound), false)
    }

    /// The analyser's own `recommendation` turned into offered sweep settings: the largest energy scale over
    /// `outcomes`' positions, applied to the settings `measuredWith`. Nil when nothing needs changing
    /// (verdict pass, no recommended bands, or already at least that much energy).
    public static func suggestedSettings(for outcomes: [MeasurementOutcome], measuredWith current: SweepSettings)
        -> (settings: SweepSettings, reaches: Bool, bands: [Double])? {
        let recs = outcomes.flatMap { $0.positions.compactMap(\.quality.recommendation) }.filter { !$0.bands.isEmpty && $0.energyScale > 1 }
        guard outcomes.contains(where: { $0.verdict != .pass }), let scale = recs.map(\.energyScale).max() else { return nil }
        let (s, reaches) = cheapestSettings(reaching: scale * current.energy)
        guard s.energy > current.energy + 1e-9 else { return nil }
        return (s, reaches, Array(Set(recs.flatMap(\.bands))).sorted())
    }

    /// Measurement sweep with `repeats` back-to-back sweeps (1 s gaps), synchronously averaged by the analyser.
    public static func sweepConfig(sampleRate: Double, levelDBFS: Double, duration: Double, repeats: Int) -> SweepConfig {
        var c = sweepConfig(sampleRate: sampleRate, levelDBFS: levelDBFS, duration: duration)
        c.repeats = max(1, repeats)
        return c
    }

    /// Room-fitting window recommended by the conformance study (docs/conformance.md, "Windowing
    /// decision"): 125 ms half-Hann left, 500 ms Tukey(0.5) right.
    public static let roomWindowing: IRWindowing = .gate(FixedGate(leftWidth: 0.125, rightWidth: 0.5,
                                                                   leftShape: .halfHann, rightShape: .tukey(taper: 0.5)))

    public static var analysisConfig: AnalysisConfig { AnalysisConfig(windowing: roomWindowing) }

    /// Measurement sweep: 20 Hz to 22 kHz (or just under Nyquist), `duration` s, peak = `level`.
    public static func sweepConfig(sampleRate: Double, levelDBFS: Double, duration: Double) -> SweepConfig {
        SweepConfig(startFrequency: 20, endFrequency: min(22_000, sampleRate / 2 * 0.95), duration: duration,
                    sampleRate: sampleRate, amplitudeDBFS: levelDBFS, leadingSilence: leadSeconds, trailingSilence: trailSeconds,
                    repeats: 1, interSweepGap: gapSeconds)
    }

    /// Level-check burst: a 1 s sweep 50 Hz–10 kHz with short silences.
    public static func levelCheckSignal(sampleRate: Double, levelDBFS: Double) -> [Float] {
        LogSweep(config: SweepConfig(startFrequency: 50, endFrequency: min(10_000, sampleRate / 2 * 0.9), duration: 1.0,
                                     sampleRate: sampleRate, amplitudeDBFS: levelDBFS, leadingSilence: 0.1,
                                     trailingSilence: 0.2)).playback
    }

    /// Analyses one take: channel 0 = microphone, channel 1 (optional) = loopback reference.
    public static func analyze(take: RecordedTake, sweep: LogSweep, micCal: MicCalibration?) throws -> PositionMeasurement {
        guard let mic = take.recording.first else { throw MeasurementError.emptyInput }
        let result = try MeasurementAnalyzer.analyze(recording: mic, sweep: sweep, config: analysisConfig)
        var delay: Int?
        if take.recording.count > 1 {
            let ref = try MeasurementAnalyzer.analyze(recording: take.recording[1], sweep: sweep, config: analysisConfig)
            delay = result.latencySamples - ref.latencySamples
        }
        let calibrated = micCal.map { $0.apply(to: result.response) } ?? result.response
        return PositionMeasurement(response: calibrated, uncalibrated: result.response, quality: result.quality,
                                   latencySamples: result.latencySamples, acousticDelaySamples: delay,
                                   appliedGainDB: take.appliedGainDB, cleanIO: take.isClean)
    }

    /// Power-averages positions and decides whether the result can be fitted.
    public static func combine(_ positions: [PositionMeasurement], sampleRate: Double) throws -> MeasurementOutcome {
        guard let first = positions.first else { throw MeasurementError.emptyInput }
        let response = positions.count == 1 ? first.response
            : try ResponseAverager.average(positions.map(\.response), method: .power, alignment: ResponseLevelAlignment.none)
        let verdict = positions.map(\.quality.verdict).max() ?? .fail
        var usable: ClosedRange<Double>? = first.quality.usableRange
        for p in positions.dropFirst() {
            guard let u = usable, let r = p.quality.usableRange else { usable = nil; break }
            let lo = max(u.lowerBound, r.lowerBound), hi = min(u.upperBound, r.upperBound)
            usable = hi > lo ? lo...hi : nil
        }
        var refusal: String?
        let codes = Set(positions.flatMap { $0.quality.issues.filter { $0.severity == .fail }.map(\.code) })
        if codes.contains(.clipping) {
            refusal = "the recording clipped. Lower the level or the input gain and measure again."
        } else if codes.contains(.sweepNotFound) {
            refusal = "the sweep wasn't found in the recording. Check the input channel and that the speaker played."
        } else if let u = usable {
            if log2(u.upperBound / u.lowerBound) < 2 {
                refusal = "only \(Fmt.range(u)) is above the noise. Reduce background noise or raise the level."
            }
        } else {
            refusal = "no part of the response is clearly above the background noise."
        }
        return MeasurementOutcome(response: response, positions: positions, verdict: verdict, usableRange: usable,
                                  refusalReason: refusal, sampleRate: sampleRate)
    }

    // MARK: Multi-position (T34)

    /// Per-position consistency of `positions` (the responses, mic-corrected) over their common usable range.
    /// Nil for fewer than two positions.
    public static func consistency(_ positions: [PositionMeasurement], usableRange: ClosedRange<Double>?) -> [PositionConsistency]? {
        guard positions.count > 1 else { return nil }
        let c = PositionConsistency.check(positions.map(\.response), band: usableRange)
        return c.count == positions.count ? c : nil
    }

    /// Plain-language note for one position's consistency (nil when it agrees with the others).
    public static func consistencyText(_ c: PositionConsistency, spot: Int) -> String? {
        let treble = Fmt.db(abs(c.trebleDeviationDB), decimals: 0, unit: " dB").replacingOccurrences(of: "+", with: "")
        let bass = Fmt.db(abs(c.bassDeviationDB), decimals: 0, unit: " dB").replacingOccurrences(of: "+", with: "")
        var parts: [String] = []
        if c.bassDiffers {
            parts.append("Position \(spot) differs from the others by \(bass) at \(Fmt.hz(c.bassFrequency)) — normal for bass: room modes change from spot to spot, which is why positions are averaged.")
        }
        if c.trebleFlagged {
            parts.append("Above 1 kHz position \(spot) differs by \(treble) at \(Fmt.hz(c.trebleFrequency)) — check the mic is pointing the same way as at the other spots, then redo it (or drop it).")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// The Measure step's overlay: every measured position (thin), the running average (bold) and optionally the
    /// target, all 1/6-octave smoothed and shifted by the average's 200 Hz–2 kHz mean so level differences stay
    /// visible. Flagged positions are drawn in the "check" style and labelled so.
    public static func positionOverlayPlot(takes: [(spot: Int, measurement: PositionMeasurement, flagged: Bool)],
                                           average: FrequencyResponse?, target: FrequencyResponse?,
                                           usableRange: ClosedRange<Double>?) -> PlotModel? {
        guard !takes.isEmpty else { return nil }
        let band: ClosedRange<Double> = 200...2000
        func smooth(_ r: FrequencyResponse) -> FrequencyResponse { r.count > 2 ? r.smoothed(octaveFraction: 6) : r }
        let avg = average.map(smooth)
        let ref = avg?.meanLevel(in: band) ?? smooth(takes[0].measurement.response).meanLevel(in: band) ?? 0
        var traces = takes.map { t in
            PlotTrace(label: "Position \(t.spot)" + (t.flagged ? " (check)" : ""), role: t.flagged ? .correction : (takes.count == 1 ? .measurement : .reference),
                      response: smooth(t.measurement.response).offset(by: -ref))
        }
        if let a = avg, takes.count > 1 { traces.append(PlotTrace(label: "Average", role: .measurement, response: a.offset(by: -ref))) }
        if let t = target { traces.append(PlotTrace(label: "Target", role: .target, response: t.offset(by: -(t.meanLevel(in: band) ?? 0)))) }
        return PlotModel(traces: traces, usableRange: usableRange)
    }

    /// Plain-language explanation of a measurement outcome.
    static func describe(_ o: MeasurementOutcome) -> [String] {
        var out: [String] = []
        if let u = o.usableRange { out.append("Trustworthy from \(Fmt.range(u)).") }
        let unreliable = Set(o.positions.flatMap(\.quality.unreliableBands)).sorted()
        if !unreliable.isEmpty {
            out.append("Too noisy around " + unreliable.map(Fmt.hz).joined(separator: ", ") + " — the correction leaves those alone.")
        }
        if let rec = o.positions.compactMap(\.quality.recommendation).first {
            var s = "To clean up \(rec.bands.map(Fmt.hz).joined(separator: ", ")): "
            if rec.suggestedRepeats > 1 {
                s += "use \(rec.suggestedRepeats) repeats of a \(Int(rec.suggestedDuration.rounded())) s sweep"
            } else {
                s += "use a \(Int(rec.suggestedDuration.rounded())) s sweep"
            }
            if rec.levelIncreaseDB > 0.5 { s += ", or play \(Fmt.db(rec.levelIncreaseDB, decimals: 0)) louder" }
            s += "."
            if !rec.unreachableBands.isEmpty {
                s += " \(rec.unreachableBands.map(Fmt.hz).joined(separator: ", ")) can't be reached this way (speaker or noise limit)."
            }
            out.append(s)
        }
        if let hum = o.positions.compactMap(\.quality.mainsHum).first {
            out.append("Mains hum at \(Fmt.hz(hum.fundamental)) in the background (a ground loop or a nearby power supply).")
        }
        if let tone = o.positions.compactMap(\.quality.tonalNoise).first {
            if let f = tone.seriesFundamental {
                out.append("A steady tone at \(Fmt.hz(f)) and its harmonics is in the background — likely a fan, pump or air-conditioning. Switch it off if you can.")
            } else if let t = tone.tones.first {
                out.append("A steady tone near \(Fmt.hz(t.frequency)) is in the background noise.")
            }
        }
        if o.positions.contains(where: { !$0.cleanIO }) {
            out.append("The audio interface reported a dropout during the sweep; consider measuring again.")
        }
        if let d = o.positions.compactMap(\.acousticDelaySamples).first, o.sampleRate > 0 {
            let ms = Double(d) / o.sampleRate * 1000
            out.append(String(format: "Microphone is %.2f ms (≈ %.2f m) from the speaker, measured against the loopback.", ms, ms / 1000 * 343))
        }
        if o.positions.count > 1 { out.append("Average of \(o.positions.count) microphone positions.") }
        if let m = o.movingMic { out.append(m.description) }
        return out
    }

    /// The fit configuration for the user's options. With `clampToUsable` the band is limited to the
    /// measurement's trustworthy range (docs/conformance.md D3).
    /// `allowTilt` (T77) lets the fitter use one broad tilt filter besides the preset's kinds.
    public static func fitConfig(preset: FitPreset, maxFilters: Int, maxBoostDB: Double, sampleRate: Double,
                                 usableRange: ClosedRange<Double>?, clampToUsable: Bool, allowTilt: Bool = false) -> FitConfig {
        var c = preset.base
        if allowTilt, !c.allowedKinds.contains(.tilt) { c.allowedKinds.append(.tilt) }
        c.maxFilters = maxFilters
        c.maxBoostDB = maxBoostDB
        if let t = c.maxTotalBoostDB { c.maxTotalBoostDB = min(t, max(maxBoostDB * 2, 0)) }
        c.sampleRate = sampleRate
        if c.fmax > sampleRate / 2 * 0.95 { c.fmax = sampleRate / 2 * 0.95 }
        if clampToUsable { c = clampBand(c, to: usableRange) }
        return c
    }

    /// Clamps `fmin/fmax` to `usable` (no-op when nil or when the overlap would be empty).
    public static func clampBand(_ config: FitConfig, to usable: ClosedRange<Double>?) -> FitConfig {
        guard let u = usable else { return config }
        var c = config
        let lo = max(c.fmin, u.lowerBound), hi = min(c.fmax, u.upperBound)
        guard hi > lo * 1.1 else { return config }
        c.fmin = lo; c.fmax = hi
        return c
    }

    /// The verification excitation: the sweep with the profile's filters applied (same DSP as the
    /// engine), *without* the preamp, renormalised to the sweep's original peak — i.e. the corrected
    /// signal played |preamp| louder than the engine would, so verification keeps the measurement's
    /// SNR (docs/conformance.md D3) while never exceeding the checked level.
    public static func correctedPlayback(_ sweep: LogSweep, eq: EQSettings) -> [Float] {
        var buf = [sweep.playback]
        let proc = BiquadProcessor(channelCount: 1, filters: eq.filters, preampDB: 0, sampleRate: sweep.sampleRate)
        proc.process(&buf)
        let originalPeak = sweep.playback.reduce(Float(0)) { max($0, abs($1)) }
        let peak = buf[0].reduce(Float(0)) { max($0, abs($1)) }
        guard peak > 0, originalPeak > 0 else { return buf[0] }
        let g = originalPeak / peak
        return buf[0].map { $0 * g }
    }

    /// Compares a verification response with the target over `band` (1/6-octave smoothing, target
    /// level-aligned over 200 Hz–2 kHz ∩ band), per octave. With `usableRange` (the verification
    /// measurement's own, T23) only `band ∩ usableRange` is judged; octaves outside it are listed as not assessed.
    ///
    /// T32: `regions` (the fit's `FitResult.regions`) are excluded from pass/fail: octaves judged on their
    /// correctable part only, and octaves less than a third correctable listed as "left alone by design".
    public static func verify(response: FrequencyResponse, target: TargetCurve, band requested: ClosedRange<Double>,
                              predicted: FrequencyResponse?, toleranceDB: Double, quality: QualityVerdict,
                              usableRange: ClosedRange<Double>? = nil, regions: [FitRegion] = []) -> VerificationOutcome {
        var band = requested
        if let u = usableRange {
            let lo = max(band.lowerBound, u.lowerBound), hi = min(band.upperBound, u.upperBound)
            if hi > lo * 1.01 { band = lo...hi }
        }
        let smoothed = response.smoothed(.fractionalOctave(6))
        let t = target.response(on: smoothed.frequencies)
        var aLo = max(200, band.lowerBound), aHi = min(2000, band.upperBound)
        if aHi <= aLo * 1.01 { aLo = band.lowerBound; aHi = band.upperBound }
        let offset = (smoothed.meanLevel(in: aLo...aHi) ?? 0) - (t.meanLevel(in: aLo...aHi) ?? 0)
        let aligned = t.offset(by: offset)
        let stats = ErrorStats.compute(response: smoothed, target: aligned, band: band)
        let correctable = ErrorStats.compute(response: smoothed, target: aligned, band: band, excluding: regions)
        var bands = stats.octaveBands.map { o -> VerificationOutcome.Band in
            if let c = correctable.octaveBands.first(where: { $0.centerFrequency == o.centerFrequency }) {
                return .init(centerFrequency: c.centerFrequency, maxAbsDB: c.maxAbsDB, rmsDB: c.rmsDB, pass: c.maxAbsDB <= toleranceDB)
            }
            let lo = max(o.centerFrequency / 2.0.squareRoot(), band.lowerBound), hi = min(o.centerFrequency * 2.0.squareRoot(), band.upperBound)
            guard let region = FitRegion.dominant(in: lo...hi, among: regions) else {
                return .init(centerFrequency: o.centerFrequency, maxAbsDB: o.maxAbsDB, rmsDB: o.rmsDB, pass: o.maxAbsDB <= toleranceDB)
            }
            return .init(centerFrequency: o.centerFrequency, maxAbsDB: o.maxAbsDB, rmsDB: o.rmsDB, pass: true, leftAlone: region)
        }
        if band != requested {
            let judged = Set(bands.map(\.centerFrequency))
            for b in ErrorStats.compute(response: smoothed, target: aligned, band: requested).octaveBands where !judged.contains(b.centerFrequency) {
                bands.append(.init(centerFrequency: b.centerFrequency, maxAbsDB: b.maxAbsDB, rmsDB: b.rmsDB, pass: true, assessed: false))
            }
            bands.sort { $0.centerFrequency < $1.centerFrequency }
        }
        var predRMS: Double?
        if let p = predicted?.smoothed(.fractionalOctave(6)) {
            let po = (smoothed.meanLevel(in: aLo...aHi) ?? 0) - (p.meanLevel(in: aLo...aHi) ?? 0)
            predRMS = smoothed.deviation(from: p.offset(by: po), in: band)?.rms
        }
        return VerificationOutcome(response: response, band: band, toleranceDB: toleranceDB, bands: bands,
                                   rmsDB: stats.rmsDB, maxAbsDB: stats.maxAbsDB, maxAbsFrequency: stats.maxAbsFrequency,
                                   predictionRMSDB: predRMS, quality: quality, regions: regions, correctable: correctable)
    }
}

// MARK: - Moving mic (T38)

/// How the wizard's Measure step measures.
public enum MeasureMethod: String, CaseIterable, Identifiable, Sendable {
    /// Log sweeps at one or several numbered spots (T34).
    case positions
    /// One continuous pink-noise capture while the mic is moved around the listening area (T38): magnitude only.
    case movingMic
    public var id: String { rawValue }
    public var displayName: String { self == .positions ? "Positions" : "Moving mic" }
}

/// What a moving-mic average was made of (shown on the Result step, stored in the profile notes).
public struct MovingMicSummary: Sendable, Equatable {
    /// Seconds of noise captured per speaker (including each segment's settle time).
    public var seconds: Double
    /// Averaged analysis frames (the left speaker's in left/right mode).
    public var frames: Int
    public var reference: MovingMicReference

    public var description: String {
        "Moving-mic average of \(Int(seconds.rounded())) s (\(frames) spectra), divided by the "
            + (reference == .loopback ? "loopback channel" : "generated noise")
            + ". Magnitude only: no impulse response or delay is measured this way."
    }
}

/// The wizard's moving-mic capture plan: the periodic pink noise at the checked level, the background pre-roll and
/// the play+record segments the capture is cut into (each segment is one `PlayRecordSession` run, so the live
/// spectrum can update between them; the noise continues where the previous segment stopped).
public struct MovingMicPlan: Sendable {
    /// Capture lengths offered per speaker, seconds.
    public static let offeredSeconds: [Double] = [20, 25, 30]
    public static let defaultSeconds = 25.0
    /// Background-noise pre-roll (nothing plays), seconds.
    public static let preRollSeconds = 1.5
    /// Analysis frames per segment (2 → ≈ 1.2 s segments at 48 kHz, the live update interval).
    public static let framesPerSegment = 2

    public let noise: PeriodicPinkNoise
    public let config: MovingMicConfig
    /// Requested capture per speaker, seconds.
    public let seconds: Double
    public let segmentSamples: Int
    public let segmentsPerPass: Int
    public let preRollSamples: Int

    /// The noise peaks exactly at `levelDBFS` (the level the Level step checked), never above it.
    public init(sampleRate: Double, levelDBFS: Double, seconds: Double) {
        noise = PeriodicPinkNoise(sampleRate: sampleRate, levelDBFS: levelDBFS)
        config = MovingMicConfig()
        self.seconds = seconds
        let probe = MovingMicAverager(noise: noise, config: config)
        segmentSamples = Int((probe.segmentSeconds(frames: Self.framesPerSegment) * sampleRate).rounded(.up))
        segmentsPerPass = max(config.minimumFrames, Int((seconds * sampleRate / Double(segmentSamples)).rounded(.up)))
        preRollSamples = Int(Self.preRollSeconds * sampleRate)
    }

    public var sampleRate: Double { noise.sampleRate }
    public var segmentSeconds: Double { Double(segmentSamples) / sampleRate }
    /// Noise playback per speaker, seconds (whole segments).
    public var secondsPerPass: Double { Double(segmentsPerPass) * segmentSeconds }
}

extension WizardAnalysis {
    /// A moving-mic result as the wizard's per-position measurement: mic calibration applied exactly as for a sweep
    /// (`MicCalibration.apply`); no latency or delay (the method has none).
    public static func movingMicMeasurement(_ r: MovingMicResult, micCal: MicCalibration?, appliedGainDB: Double,
                                            cleanIO: Bool) -> PositionMeasurement {
        let calibrated = micCal.map { $0.apply(to: r.response) } ?? r.response
        return PositionMeasurement(response: calibrated, uncalibrated: r.response, quality: r.quality, latencySamples: 0,
                                   acousticDelaySamples: nil, appliedGainDB: appliedGainDB, cleanIO: cleanIO)
    }

    /// The live moving-mic display: each speaker's running average (mic-calibrated, 1/6-octave smoothed) and the
    /// target, level-aligned over 200 Hz–2 kHz like the position overlay.
    public static func movingMicPlot(live: [(label: String, response: FrequencyResponse)], target: TargetCurve?,
                                     usableRange: ClosedRange<Double>? = nil) -> PlotModel? {
        guard let first = live.first else { return nil }
        let band: ClosedRange<Double> = 200...2000
        func smooth(_ r: FrequencyResponse) -> FrequencyResponse { r.count > 2 ? r.smoothed(octaveFraction: 6) : r }
        let ref = smooth(first.response).meanLevel(in: band) ?? 0
        var traces = live.enumerated().map { i, l in
            PlotTrace(label: l.label, role: i == 0 ? .measurement : .reference, response: smooth(l.response).offset(by: -ref))
        }
        if let t = target?.response(on: first.response.frequencies) {
            traces.append(PlotTrace(label: "Target", role: .target, response: t.offset(by: -(t.meanLevel(in: band) ?? 0))))
        }
        return PlotModel(traces: traces, usableRange: usableRange)
    }
}

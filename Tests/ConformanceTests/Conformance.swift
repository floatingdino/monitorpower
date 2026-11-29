import Foundation
import MPCore
import MPCurves
import MPFit
import MPMeasure
import MPProfile
import MPSim
import XCTest

/// Conformance criteria (justified in docs/conformance.md) and the evaluation of one case.
enum Conformance {
    // MARK: Criteria

    /// Smoothing at which corrected responses are judged against the target.
    static let judgeSmoothing = 6
    /// Smoothing at which `FitResult.predicted` is compared with the re-measurement (the fitter's own).
    static let predictionSmoothing = 12

    struct Tolerance: Codable, Equatable {
        /// Max |corrected − target| (dB) in the tight band, after exclusions.
        var maxAbsDB: Double
        /// RMS (dB) in the tight band, after exclusions.
        var rmsDB: Double
        /// Above-transition (loose) band: after RMS may exceed before RMS by at most this.
        var looseSlackDB: Double = 0.1
        /// Prediction vs re-measurement over the fit band (1/12 oct, nulls excluded).
        var predictionMaxDB: Double = 1.0
        var predictionRMSDB: Double = 0.25
        /// Allowed filter gain (dB, preamp excluded) below the speaker's −3 dB corner.
        var rolloffBoostDB: Double = 0.5
        /// Required peak (dBFS) of full-scale test signals through the correction.
        var maxPeakDBFS: Double = 0.0
        /// Max dB difference between the Equalizer APO round trip and the fitted EQ.
        var apoRoundTripDB: Double = 0.05

        static let room = Tolerance(maxAbsDB: 3, rmsDB: 1.5)
        static let headphone = Tolerance(maxAbsDB: 3, rmsDB: 1.0)
    }

    enum Preset: String, Codable {
        case room, headphone
        var fitConfig: FitConfig { self == .room ? .room : .headphone }
    }

    /// What the quality gate is allowed / required to do for a case.
    enum Expectation: String, Codable {
        /// Measurement must pass the gate and the correction must meet the criteria.
        case converge
        /// Measurement must be refused (verdict .fail); nothing may be fitted.
        case refuse
        /// Either refused by the gate, or (if accepted) must meet the criteria.
        case convergeOrRefuse
    }

    struct Bands: Codable, Equatable {
        /// Tight band: full correction expected (room: below the transition frequency).
        var tight: ClosedRange<Double>
        /// Loose band: by design only broad cuts (room preset above the transition); "no worse".
        var loose: ClosedRange<Double>?
        /// Whole judged band ("never worse" overall).
        var overall: ClosedRange<Double>

        static let room = Bands(tight: 20...300, loose: 300...20_000, overall: 20...20_000)
        static let headphone = Bands(tight: 20...16_000, loose: nil, overall: 20...16_000)
    }

    struct Case {
        var id: String
        var scenario: SimScenario
        var target: TargetCurve
        var preset: Preset
        var window: Harness.Window = Harness.productWindow
        var calibrate: Bool = true
        /// Number of mic positions (≥ 2 = spatial power average; re-measured at every position).
        var positions: Int = 1
        var bands: Bands
        var tolerance: Tolerance
        var expectation: Expectation = .converge
        /// When set, the case is a known (strict) expected failure with this diagnosis.
        var knownIssue: String? = nil
        /// Override of the preset's fit config.
        var fitConfig: FitConfig? = nil

        var config: FitConfig { fitConfig ?? preset.fitConfig }
        var cacheKey: String { scenario.name }
    }

    // MARK: Outcome (also the JSON report row)

    struct RegionStats: Codable, Equatable {
        var lo: Double, hi: Double
        var beforeRMS: Double, beforeMax: Double
        var afterRMS: Double, afterMax: Double
        var afterMaxFrequency: Double
        var excludedOctaves: Double
    }

    struct Outcome: Codable {
        var id: String
        var scenario: String
        var target: String
        var preset: String
        var window: String
        var calibrated: Bool
        var positions: Int
        var verdict: String
        var refused: Bool
        var tight: RegionStats?
        var loose: RegionStats?
        var overall: RegionStats?
        var trueTightAfterRMS: Double?
        var trueOverallAfterRMS: Double?
        var trueOverallAfterMax: Double?
        var filterCount: Int
        var preampDB: Double
        var maxCascadeGainDB: Double
        var predictionRMS: Double?
        var predictionMax: Double?
        var rolloffMaxBoostDB: Double?
        var rolloffBelowHz: Double?
        var sweepPeakDBFS: Double?
        var sinePeakDBFS: Double?
        var noisePeakDBFS: Double?
        var l1BoundDBFS: Double?
        var apoMaxDiffDB: Double?
        var nativeRoundTrip: Bool?
        var exclusions: [String]
        /// `QualityReport.usableRange` the fit band was clamped to (Hz), if any.
        var usableRange: [Double]? = nil
        /// Sample peak of a full-scale sweep through the filters (preamp excluded), from MPFit.
        var fitSweepPeakDB: Double? = nil
        var fitWarnings: [String]
        var qualityReasons: [String]
        var pass: Bool
        var failures: [String]
        var knownIssue: String?
        var filters: [String]
    }

    // MARK: Evaluation

    /// Runs the whole loop for `c` and checks every criterion. Returns the outcome (failures listed,
    /// never asserted here; see `assertOutcome`).
    static func run(_ c: Case) throws -> Outcome {
        let fs = Harness.fs
        let systems: [SimulatedSystem] = c.positions > 1
            ? c.scenario.positions(count: c.positions).map(\.system) : [c.scenario.system]
        let keys: [String] = c.positions > 1
            ? (0..<c.positions).map { "\(c.cacheKey)@pos\($0)" } : [c.cacheKey]
        var failures: [String] = []

        let ms = try zip(keys, systems).map { try Harness.cachedMeasurement(key: $0, $1, window: c.window, calibrate: c.calibrate) }
        let worst = ms.map(\.result.quality.verdict).max() ?? .pass
        let reasons = Array(Set(ms.flatMap(\.result.quality.reasons))).sorted()
        var out = Outcome(id: c.id, scenario: c.scenario.name, target: c.target.id, preset: c.preset.rawValue,
                          window: c.window.rawValue, calibrated: c.calibrate, positions: c.positions,
                          verdict: "\(worst)", refused: worst == .fail, filterCount: 0, preampDB: 0,
                          maxCascadeGainDB: 0, exclusions: [], fitWarnings: [], qualityReasons: reasons,
                          pass: false, failures: [], knownIssue: c.knownIssue, filters: [])

        // Quality gate.
        if worst == .fail {
            if c.expectation == .converge { failures.append("measurement refused by quality gate but expected to converge") }
            out.failures = failures
            out.pass = failures.isEmpty
            return out
        }
        if c.expectation == .refuse {
            failures.append("measurement accepted (verdict \(worst)) but must be refused")
        }

        // Average + fit. The fit band is clamped to the measurement's trustworthy band (D3):
        // `QualityReport.usableRange`, intersected over all positions.
        let measured = c.positions > 1
            ? try ResponseAverager.average(ms.map(\.calibrated), method: .power)
            : ms[0].calibrated
        let grid = measured.frequencies
        var config = c.config
        let usable = ms.compactMap(\.result.quality.usableRange)
        if usable.count == ms.count, let lo = usable.map(\.lowerBound).max(), let hi = usable.map(\.upperBound).min() {
            config = config.restricted(to: lo...max(lo, hi))
            out.usableRange = [lo, hi]
        }
        let fit = PEQFitter.fit(measurement: measured, target: c.target.response(on: grid), config: config)
        out.filterCount = fit.filters.count
        out.preampDB = fit.preampDB
        out.maxCascadeGainDB = fit.maxCascadeGainDB
        out.fitSweepPeakDB = fit.sweepPeakDB
        out.fitWarnings = fit.warnings
        out.filters = fit.filters.map {
            String(format: "%@ %.1f Hz %+.2f dB Q %.2f", $0.kind.rawValue, $0.frequency, $0.gainDB, $0.q)
        }

        // Profile + round trips.
        let profile = Harness.makeProfile(name: c.id, kind: c.preset == .room ? .speakers : .headphones,
                                          fit: fit, target: c.target, measured: measured)
        let rt = try Harness.roundTrip(profile)
        out.nativeRoundTrip = rt.nativeEqual
        out.apoMaxDiffDB = rt.apoMaxDiffDB
        if !rt.nativeEqual { failures.append("native .mpprofile round trip changed the profile") }
        if rt.apoMaxDiffDB > c.tolerance.apoRoundTripDB {
            failures.append(String(format: "Equalizer APO round trip differs by %.3f dB", rt.apoMaxDiffDB))
        }
        let eq = rt.appliedEQ

        // Re-measure through the correction at every position.
        let corr = try systems.map { try Harness.measure($0, window: c.window, calibrate: c.calibrate, eq: eq) }
        if let bad = corr.first(where: { $0.result.quality.verdict == .fail }) {
            let why = bad.result.quality.issues.first(where: { $0.severity == .fail })?.message ?? "verdict fail"
            failures.append("corrected re-measurement failed the quality gate: " + String(why.prefix(140)))
        }
        let corrected = (c.positions > 1
            ? try ResponseAverager.average(corr.map(\.calibrated), method: .power)
            : corr[0].calibrated).offset(by: -eq.preampDB)

        // Judge at 1/6 octave against the fitter's level-aligned target.
        let target = fit.alignedTarget.resampled(to: grid)!
        let before = measured.smoothed(octaveFraction: judgeSmoothing)
        let after = corrected.smoothed(octaveFraction: judgeSmoothing)
        // Judging starts where the speaker's own roll-off is < 1 dB (boosting is forbidden below −3 dB).
        let corner = c.preset == .room ? speakerCorner(systems[0], downDB: 1) : nil
        let excl = exclusions(before: before, target: target, config: config, fitBand: fit.band,
                              measured: measured, speakerCorner: corner)
        out.exclusions = excl.map { String(format: "%@ %.0f–%.0f Hz", $0.reason, $0.range.lowerBound, $0.range.upperBound) }
        let ranges = excl.map(\.range)
        out.tight = stats(before: before, after: after, target: target, band: c.bands.tight, excluding: ranges)
        if let l = c.bands.loose {
            out.loose = stats(before: before, after: after, target: target, band: l, excluding: ranges)
        }
        out.overall = stats(before: before, after: after, target: target, band: c.bands.overall, excluding: ranges)

        if let t = out.tight {
            if t.afterMax > c.tolerance.maxAbsDB {
                failures.append(String(format: "tight band %.0f–%.0f Hz: max deviation %.2f dB @ %.0f Hz > %.1f dB",
                                       t.lo, t.hi, t.afterMax, t.afterMaxFrequency, c.tolerance.maxAbsDB))
            }
            if t.afterRMS > c.tolerance.rmsDB {
                failures.append(String(format: "tight band %.0f–%.0f Hz: RMS %.2f dB > %.1f dB",
                                       t.lo, t.hi, t.afterRMS, c.tolerance.rmsDB))
            }
        }
        if let l = out.loose, l.afterRMS > l.beforeRMS + c.tolerance.looseSlackDB {
            failures.append(String(format: "loose band %.0f–%.0f Hz made worse: RMS %.2f → %.2f dB",
                                   l.lo, l.hi, l.beforeRMS, l.afterRMS))
        }
        if let o = out.overall, o.afterRMS > o.beforeRMS + c.tolerance.looseSlackDB {
            failures.append(String(format: "overall %.0f–%.0f Hz made worse: RMS %.2f → %.2f dB",
                                   o.lo, o.hi, o.beforeRMS, o.afterRMS))
        }

        // Ground truth (position 0, what the listener gets; mic colouration excluded).
        let truth = systems[0].trueResponse(on: grid, sampleRate: fs, components: .withoutMicrophone,
                                            correction: eq.filters, preampDB: eq.preampDB)
        let trueAfter = FrequencyResponse(frequencies: grid, magnitudeDB: truth.magnitudeDB)
            .offset(by: -eq.preampDB).smoothed(octaveFraction: judgeSmoothing)
        out.trueTightAfterRMS = stats(before: before, after: trueAfter, target: target, band: c.bands.tight,
                                      excluding: ranges)?.afterRMS
        let trueOverall = stats(before: before, after: trueAfter, target: target, band: c.bands.overall, excluding: ranges)
        out.trueOverallAfterRMS = trueOverall?.afterRMS
        out.trueOverallAfterMax = trueOverall?.afterMax

        // Prediction check: FitResult.predicted vs the re-measured corrected response, both at the
        // fitter's smoothing, over the fit band, nulls excluded.
        let after12 = corrected.smoothed(octaveFraction: predictionSmoothing)
        if let p = fit.predicted.resampled(to: grid),
           let d = maskedDeviation(after12, p, band: fit.band, excluding: excl.filter { $0.reason == "null" }.map(\.range)) {
            out.predictionRMS = d.rms
            out.predictionMax = d.maxAbs
            if d.maxAbs > c.tolerance.predictionMaxDB || d.rms > c.tolerance.predictionRMSDB {
                failures.append(String(format: "prediction disagrees with re-measurement: RMS %.2f dB, max %.2f dB @ %.0f Hz",
                                       d.rms, d.maxAbs, d.maxAbsFrequency))
            }
        }

        // No boost into the loudspeaker's roll-off (speaker presets only).
        if c.preset == .room, let rb = rolloffBoost(system: systems[0], eq: eq) {
            out.rolloffMaxBoostDB = rb.maxBoost
            out.rolloffBelowHz = rb.corner
            if rb.maxBoost > c.tolerance.rolloffBoostDB {
                failures.append(String(format: "boosts %.2f dB into the speaker roll-off (below %.0f Hz)", rb.maxBoost, rb.corner))
            }
        }

        // Headroom: full-scale signals through the correction must not clip.
        let h = Harness.headroom(eq)
        out.sweepPeakDBFS = h.sweepPeakDBFS
        out.sinePeakDBFS = h.worstSinePeakDBFS
        out.noisePeakDBFS = h.noisePeakDBFS
        out.l1BoundDBFS = h.l1BoundDBFS
        if h.sweepPeakDBFS > c.tolerance.maxPeakDBFS || h.worstSinePeakDBFS > c.tolerance.maxPeakDBFS {
            failures.append(String(format: "full-scale signal clips after correction: sweep %.2f dBFS, sine %.2f dBFS",
                                   h.sweepPeakDBFS, h.worstSinePeakDBFS))
        }

        out.failures = failures
        out.pass = failures.isEmpty
        return out
    }

    // MARK: Exclusions (by design)

    struct Exclusion { var reason: String; var range: ClosedRange<Double> }

    /// Regions excluded from the tight/loose/overall judgement *by design*:
    /// - "null": narrow deep dips, found with the rule `FitConfig.nullProtection` documents — EQ
    ///   cannot fill them and the fitter deliberately leaves them alone;
    /// - "rolloff": the loudspeaker's LF roll-off region, i.e. below its −1 dB point (from the sim's
    ///   ground truth, not from the fitter's heuristic) — the correction must never boost below the
    ///   −3 dB corner and is not expected to lift the knee, so the target is unreachable there;
    /// - "boostCap": where reaching the target needs more boost than `FitConfig.maxTotalBoostDB`;
    /// - "aboveFit"/"belowFit": outside the band the fitter actually used.
    /// Margins add the fitter's smoothing and the judging smoothing half-widths.
    static func exclusions(before: FrequencyResponse, target: FrequencyResponse, config: FitConfig,
                           fitBand: ClosedRange<Double>, measured: FrequencyResponse,
                           speakerCorner: Double?) -> [Exclusion] {
        var out: [Exclusion] = []
        let judgeHalf = 0.5 / Double(judgeSmoothing)
        if let np = config.nullProtection {
            for n in detectNulls(measured, band: fitBand, protection: np) {
                let m = n.width / 2 + config.smoothing.smoothing.bandwidthOctaves(at: n.center) + 1.0 / 48 + judgeHalf
                out.append(Exclusion(reason: "null", range: (n.start * pow(2, -m))...(n.end * pow(2, m))))
            }
        }
        if let fc = speakerCorner {
            out.append(Exclusion(reason: "rolloff", range: 1...(fc * pow(2, judgeHalf))))
        }
        if let cap = config.maxTotalBoostDB, let t = target.resampled(to: before.frequencies) {
            // Contiguous runs where target − measurement exceeds the cap.
            var runStart: Double? = nil
            var prev = before.frequencies.first ?? 20
            for (i, f) in before.frequencies.enumerated() {
                let need = t.magnitudeDB[i] - before.magnitudeDB[i]
                if need > cap { if runStart == nil { runStart = f } }
                else if let a = runStart {
                    out.append(Exclusion(reason: "boostCap", range: (a * pow(2, -judgeHalf))...(prev * pow(2, judgeHalf))))
                    runStart = nil
                }
                prev = f
            }
            if let a = runStart { out.append(Exclusion(reason: "boostCap", range: (a * pow(2, -judgeHalf))...prev)) }
        }
        if fitBand.upperBound < 19_999 {
            out.append(Exclusion(reason: "aboveFit", range: fitBand.upperBound...24_000))
        }
        if fitBand.lowerBound > 20.001 {
            out.append(Exclusion(reason: "belowFit", range: 1...fitBand.lowerBound))
        }
        return out
    }

    struct Null { var start: Double; var end: Double; var center: Double; var width: Double }

    /// Same rule as `NullProtection` documents: 1/48-oct-smoothed response more than depth/2 below
    /// its ±1/3-oct running median, deepest point ≥ depth, narrower than maxWidthOctaves.
    static func detectNulls(_ m: FrequencyResponse, band: ClosedRange<Double>, protection np: NullProtection) -> [Null] {
        let ppo = 48.0
        let g = FrequencyGrid.logSpaced(fmin: band.lowerBound, fmax: band.upperBound, pointsPerOctave: ppo)
        guard g.count > 4, let light = m.smoothed(octaveFraction: 48).resampled(to: g) else { return [] }
        let y = light.magnitudeDB
        let half = Int(ppo / 3)
        let dev: [Double] = y.indices.map { i in
            let w = Array(y[max(0, i - half)...min(y.count - 1, i + half)]).sorted()
            let med = w.count % 2 == 1 ? w[w.count / 2] : (w[w.count / 2 - 1] + w[w.count / 2]) / 2
            return y[i] - med
        }
        var out: [Null] = []
        var i = 0
        while i < dev.count {
            guard dev[i] < -np.minDepthDB / 2 else { i += 1; continue }
            var j = i, deepest = i
            while j < dev.count, dev[j] < -np.minDepthDB / 2 { if dev[j] < dev[deepest] { deepest = j }; j += 1 }
            let width = log2(g[j - 1] / g[i]) + 1 / ppo
            if dev[deepest] <= -np.minDepthDB, width < np.maxWidthOctaves {
                out.append(Null(start: g[i], end: g[j - 1], center: (g[i] * g[j - 1]).squareRoot(), width: width))
            }
            i = j
        }
        return out
    }

    // MARK: Metrics

    struct Dev { var rms: Double; var maxAbs: Double; var mean: Double; var maxAbsFrequency: Double }

    /// Deviation of `a` from `b` on a's grid points inside `band` and outside `excluding`
    /// (grid is log-spaced, so point weighting = log-frequency weighting).
    static func maskedDeviation(_ a: FrequencyResponse, _ b: FrequencyResponse, band: ClosedRange<Double>,
                                excluding: [ClosedRange<Double>]) -> Dev? {
        guard let br = b.resampled(to: a.frequencies) else { return nil }
        var s2 = 0.0, s = 0.0, n = 0, mx = 0.0, mxf = band.lowerBound
        for (i, f) in a.frequencies.enumerated() where band.contains(f) && !excluding.contains(where: { $0.contains(f) }) {
            let d = a.magnitudeDB[i] - br.magnitudeDB[i]
            s += d; s2 += d * d; n += 1
            if abs(d) > mx { mx = abs(d); mxf = f }
        }
        guard n > 0 else { return nil }
        return Dev(rms: (s2 / Double(n)).squareRoot(), maxAbs: mx, mean: s / Double(n), maxAbsFrequency: mxf)
    }

    static func stats(before: FrequencyResponse, after: FrequencyResponse, target: FrequencyResponse,
                      band: ClosedRange<Double>, excluding: [ClosedRange<Double>]) -> RegionStats? {
        guard let b = maskedDeviation(before, target, band: band, excluding: excluding),
              let a = maskedDeviation(after, target, band: band, excluding: excluding) else { return nil }
        // Excluded octaves inside the band.
        let g = FrequencyGrid.logSpaced(fmin: band.lowerBound, fmax: band.upperBound, pointsPerOctave: 96)
        let ex = Double(g.filter { f in excluding.contains { $0.contains(f) } }.count) / 96
        return RegionStats(lo: band.lowerBound, hi: band.upperBound, beforeRMS: b.rms, beforeMax: b.maxAbs,
                           afterRMS: a.rms, afterMax: a.maxAbs, afterMaxFrequency: a.maxAbsFrequency,
                           excludedOctaves: ex)
    }

    /// The loudspeaker's LF corner from the sim's anechoic speaker truth, relative to its
    /// 200 Hz–2 kHz mean: the highest frequency below 200 Hz where it is ≥ `downDB` down. nil when
    /// the speaker is not that far down anywhere in 20–200 Hz.
    static func speakerCorner(_ system: SimulatedSystem, downDB: Double = 3) -> Double? {
        let g = FrequencyGrid.logSpaced(fmin: 10, fmax: 2_000, pointsPerOctave: 96)
        let spk = system.trueResponse(on: g, sampleRate: Harness.fs, components: .anechoicSpeaker)
        guard let ref = spk.meanLevel(in: 200...2_000),
              let ci = g.indices.last(where: { g[$0] < 200 && spk.magnitudeDB[$0] < ref - downDB }), g[ci] >= 20 else { return nil }
        return g[ci]
    }

    /// Max filter gain (preamp excluded) at and below the loudspeaker's −3 dB LF corner.
    static func rolloffBoost(system: SimulatedSystem, eq: EQSettings) -> (maxBoost: Double, corner: Double)? {
        guard let corner = speakerCorner(system) else { return nil }
        let below = FrequencyGrid.logSpaced(fmin: 10, fmax: corner, pointsPerOctave: 96)
        let resp = FilterCascade.response(filters: eq.filters, preampDB: 0, frequencies: below, sampleRate: Harness.fs)
        return (resp.magnitudeDB.max() ?? 0, corner)
    }

    // MARK: Parallel execution

    /// Runs cases concurrently (the libraries are value-typed and re-entrant); results keep input
    /// order. Measurements of each distinct system are made once first, so cases share them.
    static func runAll(_ cases: [Case]) -> [Result<Outcome, Error>] {
        var warm: [(String, SimulatedSystem, Harness.Window, Bool)] = []
        var seen = Set<String>()
        for c in cases {
            let systems = c.positions > 1 ? c.scenario.positions(count: c.positions).map(\.system) : [c.scenario.system]
            let keys = c.positions > 1 ? (0..<c.positions).map { "\(c.cacheKey)@pos\($0)" } : [c.cacheKey]
            for (k, s) in zip(keys, systems) where seen.insert("\(k)|\(c.window)|\(c.calibrate)").inserted {
                warm.append((k, s, c.window, c.calibrate))
            }
        }
        DispatchQueue.concurrentPerform(iterations: warm.count) { i in
            let w = warm[i]
            _ = try? Harness.cachedMeasurement(key: w.0, w.1, window: w.2, calibrate: w.3)
        }
        var results = [Result<Outcome, Error>?](repeating: nil, count: cases.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: cases.count) { i in
            let r = Result { try run(cases[i]) }
            lock.lock(); results[i] = r; lock.unlock()
        }
        return results.map { $0! }
    }

    // MARK: Assertions

    /// Asserts the outcome; a case with `knownIssue` is wrapped in a strict `XCTExpectFailure`.
    static func assertOutcome(_ o: Outcome, knownIssue: String?, file: StaticString = #filePath, line: UInt = #line) {
        let body = {
            XCTAssertTrue(o.pass, "\(o.id): " + o.failures.joined(separator: " | "), file: file, line: line)
        }
        if let k = knownIssue {
            XCTExpectFailure(k, strict: true) { body() }
        } else {
            body()
        }
    }

    static func summary(_ o: Outcome) -> String {
        func r(_ s: RegionStats?) -> String {
            guard let s else { return "—" }
            return String(format: "%.2f→%.2f rms, %.2f→%.2f max", s.beforeRMS, s.afterRMS, s.beforeMax, s.afterMax)
        }
        return "[T10] \(o.id) verdict=\(o.verdict) refused=\(o.refused) tight[\(r(o.tight))] loose[\(r(o.loose))] overall[\(r(o.overall))] "
            + String(format: "n=%d pre=%.2f pred=%.2f/%.2f roll=%.2f peak=%.2f true=%.2f ",
                     o.filterCount, o.preampDB, o.predictionRMS ?? -1, o.predictionMax ?? -1,
                     o.rolloffMaxBoostDB ?? -99, max(o.sweepPeakDBFS ?? -99, o.sinePeakDBFS ?? -99), o.trueTightAfterRMS ?? -1)
            + "pass=\(o.pass) " + o.failures.joined(separator: " | ") + " excl=\(o.exclusions)"
    }
}

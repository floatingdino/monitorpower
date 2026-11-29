import Foundation
import MPCore
import MPCurves
import MPFit
import MPMeasure
import MPProfile
import MPSim
import XCTest

/// Spatial averaging, small-speaker, mic-calibration, latency/drift, clipping and headroom cases.
final class RobustnessTests: XCTestCase {
    func runCases(_ cases: [Conformance.Case], file: StaticString = #filePath, line: UInt = #line) -> [Conformance.Outcome] {
        let cases = cases.map { c -> Conformance.Case in
            var c = c
            if c.knownIssue == nil { c.knownIssue = KnownIssues.diagnosis(for: c.id) }
            return c
        }
        var out: [Conformance.Outcome] = []
        for (c, r) in zip(cases, Conformance.runAll(cases)) {
            switch r {
            case .success(let o):
                ConformanceReport.shared.record(o)
                Conformance.assertOutcome(o, knownIssue: c.knownIssue, file: file, line: line)
                out.append(o)
            case .failure(let e):
                XCTFail("\(c.id): pipeline threw \(e)", file: file, line: line)
            }
        }
        return out
    }

    // MARK: Spatial averaging

    /// Five mic positions (perturbed reflections ±30 %, mode gains ±3 dB), power-averaged; the
    /// correction is verified by re-measuring at all five positions and averaging again.
    func testSpatialAverageFivePositions() throws {
        let sc = SimScenario.bookshelfSmallRoom
        let outcomes = runCases(ConformanceScenarios.roomTargets.map { t in
            Conformance.Case(id: "spatial5/\(sc.name)/\(t.id)", scenario: sc, target: t, preset: .room, positions: 5,
                             bands: .room, tolerance: .room)
        })
        XCTAssertEqual(outcomes.count, 3)
    }

    // MARK: Small (5") monitor

    /// The user's case: a 5" monitor with little output below ~70 Hz. Whatever the target asks for,
    /// the roll-off must not be boosted (checked by every case's roll-off criterion, ≤ +0.5 dB of
    /// filter gain at or below the −3 dB corner).
    func testSmallMonitorIsNotBoostedIntoRolloff() throws {
        let sc = ConformanceScenarios.smallMonitorRoom
        let outcomes = runCases(ConformanceScenarios.roomTargets.map { t in
            Conformance.Case(id: "\(sc.name)/\(t.id)", scenario: sc, target: t, preset: .room,
                             bands: .room, tolerance: .room)
        })
        for o in outcomes { XCTAssertNotNil(o.rolloffMaxBoostDB, "\(o.id): corner not found") }
    }

    // MARK: Microphone calibration

    /// The cal-file path is faithful: what `MicCalibration.parse` reads back equals the mic's data.
    func testCalibrationFileRoundTrip() throws {
        let mic = SimScenario.colouredMic.system.microphone
        let cal = try Harness.parsedCalibration(for: mic)
        XCTAssertEqual(cal.serialNumber, "7001234")
        XCTAssertEqual(cal.orientation, .ninetyDegrees)
        XCTAssertEqual(cal.sensitivityDB ?? .nan, mic.sensitivityDB, accuracy: 0.001)
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 48)
        let truth = mic.calibrationData(on: grid)
        let maxErr = zip(grid, truth.magnitudeDB).map { abs(cal.deviation(at: $0) - $1) }.max() ?? 0
        XCTAssertLessThan(maxErr, 0.01)
    }

    /// Coloured mic: fitting without the calibration file corrects the *mic*, not the speaker. Judged on
    /// the ground truth (what the listener hears), calibration must matter.
    func testColouredMicCalibrationMatters() throws {
        let sc = SimScenario.colouredMic
        let cases = [true, false].map { cal in
            Conformance.Case(id: "colouredMic/flat/\(cal ? "calibrated" : "uncalibrated")", scenario: sc, target: .flat,
                             preset: .room, calibrate: cal, bands: .room, tolerance: .room)
        }
        let results = Conformance.runAll(cases)
        guard case .success(let with) = results[0], case .success(let without) = results[1] else {
            return XCTFail("pipeline threw")
        }
        // The uncalibrated run is judged on the truth only: its measured numbers look fine by
        // construction (the mic colours before and after alike), which is exactly the trap.
        var w = without
        w.failures = []
        if let t = w.trueOverallAfterRMS, let c = with.trueOverallAfterRMS, t < c + 0.5 {
            w.failures.append(String(format: "uncalibrated true RMS %.2f dB not clearly worse than calibrated %.2f dB", t, c))
        }
        w.pass = w.failures.isEmpty
        w.knownIssue = nil
        var c = with
        c.knownIssue = KnownIssues.diagnosis(for: c.id)
        ConformanceReport.shared.record(c)
        Conformance.assertOutcome(c, knownIssue: c.knownIssue)
        ConformanceReport.shared.record(w)
        XCTAssertTrue(w.pass, w.failures.joined(separator: "; "))
        ConformanceReport.shared.note("Mic calibration (colouredMic, flat target, true response 20 Hz–20 kHz, 1/6 oct)", [
            String(format: "calibrated:   true RMS %.2f dB, max %.2f dB", with.trueOverallAfterRMS ?? -1, with.trueOverallAfterMax ?? -1),
            String(format: "uncalibrated: true RMS %.2f dB, max %.2f dB (measured RMS %.2f dB — looks fine, is not)",
                   without.trueOverallAfterRMS ?? -1, without.trueOverallAfterMax ?? -1, without.overall?.afterRMS ?? -1),
        ])
    }

    // MARK: Latency and clock drift

    func testLatencyIsFoundAndDriftDoesNotBreakTheLoop() throws {
        // Latency estimates.
        for (sc, expected) in [(SimScenario.idealFlat, 256.0), (.bookshelfSmallRoom, 1234), (.driftingClock, 700.5)] {
            let m = try Harness.cachedMeasurement(key: sc.name, sc.system, window: Harness.productWindow)
            // The drifting capture clock stretches the recording; the IR peak moves by ≤ 20 ppm × sweep position.
            let tol = sc.system.interface.clockOffsetPPM != 0 ? 3.0 : 0.6
            XCTAssertEqual(m.result.fractionalLatencySamples, expected, accuracy: tol, sc.name)
        }
        // A non-trivial speaker behind separate, drifting clocks (20 ppm and a pessimistic 100 ppm),
        // with fractional latency: the whole loop must still meet the criteria.
        var cases: [Conformance.Case] = []
        for ppm in [20.0, 100.0] {
            var s = SimScenario.brightSpeaker.system
            s.interface = AudioInterface(latencySamples: 700.5, clockOffsetPPM: ppm)
            s.seed = 0xD1F7 &+ UInt64(ppm)
            let sc = SimScenario(name: "brightSpeakerDrift\(Int(ppm))ppm", summary: "brightSpeaker, \(ppm) ppm drift",
                                 kind: .anechoic, system: s)
            cases.append(Conformance.Case(id: "\(sc.name)/flat", scenario: sc, target: .flat, preset: .room,
                                          bands: .room, tolerance: .room))
        }
        _ = runCases(cases)
    }

    // MARK: Clipping

    /// A clipped recording must be refused by the quality gate, never fitted.
    func testClippedMeasurementIsRefused() throws {
        let sc = SimScenario.clippingInterface
        let m = try Harness.cachedMeasurement(key: sc.name, sc.system, window: Harness.productWindow)
        XCTAssertEqual(m.result.quality.verdict, .fail)
        XCTAssertTrue(m.result.quality.issues.contains { $0.code == .clipping }, m.result.quality.reasons.joined(separator: "; "))
        XCTAssertGreaterThan(m.result.quality.clippedSampleCount, 0)
        let o = try Conformance.run(Conformance.Case(id: "clippingInterface/refusal", scenario: sc, target: .flat,
                                                     preset: .room, bands: .room, tolerance: .room, expectation: .refuse))
        XCTAssertTrue(o.refused)
        XCTAssertEqual(o.filterCount, 0, "a refused measurement must not produce filters")
        XCTAssertTrue(o.pass, o.failures.joined(separator: "; "))
    }

    // MARK: Headroom

    /// Deterministic reproduction of a correction (fitted by an earlier run of this suite to
    /// boomySubwooferRoom / B&K with the frequency-dependent window) whose old, steady-state-only
    /// preamp (−1.06 dB) let a full-scale sweep reach +0.77 dBFS: high-Q +3 dB boosts next to
    /// −15 dB cuts ring. D2 fix: `PEQFitter.preamp` takes max(steady-state peak, full-scale sweep
    /// peak) + margin, so both the sine and the sweep stay ≤ −margin dBFS.
    func testPreampKeepsFullScaleSweepBelowClipping() {
        let filters = [
            PEQFilter(kind: .peaking, frequency: 28.2, gainDB: 2.99, q: 9.37),
            PEQFilter(kind: .peaking, frequency: 32.2, gainDB: -15, q: 3.5),
            PEQFilter(kind: .peaking, frequency: 48.5, gainDB: -8.97, q: 7.61),
            PEQFilter(kind: .peaking, frequency: 62.0, gainDB: -10.23, q: 8.81),
            PEQFilter(kind: .peaking, frequency: 69.2, gainDB: 3, q: 3.27),
            PEQFilter(kind: .peaking, frequency: 96.7, gainDB: -5.69, q: 10),
            PEQFilter(kind: .peaking, frequency: 201.4, gainDB: 1.64, q: 1.75),
            PEQFilter(kind: .peaking, frequency: 306.1, gainDB: -3, q: 1.5),
            PEQFilter(kind: .peaking, frequency: 5789.9, gainDB: -1.55, q: 0.5),
            PEQFilter(kind: .peaking, frequency: 17118.7, gainDB: -3, q: 0.5),
        ]
        let margin = FitConfig.room.preampMarginDB
        let preamp = PEQFitter.preamp(for: filters, sampleRate: Harness.fs, marginDB: margin)
        let steady = PEQFitter.maxGain(filters: filters, sampleRate: Harness.fs).gainDB
        let sweepPeak = PEQFitter.sweepPeak(filters: filters, sampleRate: Harness.fs)
        let h = Harness.headroom(EQSettings(preampDB: preamp, filters: filters))
        ConformanceReport.shared.note("Headroom reproduction (D2)", [
            String(format: "max cascade gain %.2f dB, full-scale sweep peak through the filters %.2f dBFS", steady, sweepPeak),
            String(format: "old steady-state preamp %.2f dB; new preamp %.2f dB = −(max of the two + %.1f dB margin)",
                   -(steady + margin), preamp, margin),
            String(format: "full-scale sine at max-gain frequency: %.2f dBFS", h.worstSinePeakDBFS),
            String(format: "full-scale 10 Hz–20 kHz 2 s sweep: %.2f dBFS", h.sweepPeakDBFS),
            String(format: "full-scale-peak white noise: %.2f dBFS; L1 worst case: %.2f dBFS (not bounded; engine limiter)",
                   h.noisePeakDBFS, h.l1BoundDBFS),
        ])
        XCTAssertLessThanOrEqual(h.worstSinePeakDBFS, -margin + 0.01)
        XCTAssertLessThanOrEqual(h.sweepPeakDBFS, -margin + 0.01, "full-scale sweep clips after the correction")
        XCTAssertEqual(preamp, -(max(steady, sweepPeak) + margin), accuracy: 1e-9)
    }

    // MARK: Prediction (suggested fix evidence)

    /// D4: `FitResult.predicted` must be smooth(measurement + correction) — for narrow filters on
    /// high-Q modes smoothing does not commute with adding the correction, and a re-measurement
    /// shows the former. Checked against an independent computation and the re-measurement.
    func testPredictionSmoothingOrder() throws {
        let sc = SimScenario.boomySubwooferRoom
        let m = try Harness.cachedMeasurement(key: sc.name, sc.system, window: Harness.productWindow)
        let grid = m.calibrated.frequencies
        let fit = PEQFitter.fit(measurement: m.calibrated, target: TargetCurve.flat.response(on: grid), config: .room)
        let eq = EQSettings(preampDB: fit.preampDB, filters: fit.filters)
        let re = try Harness.measure(sc.system, window: Harness.productWindow, eq: eq).calibrated
            .offset(by: -fit.preampDB).smoothed(octaveFraction: Conformance.predictionSmoothing)
        let c = FilterCascade.response(filters: fit.filters, frequencies: grid, sampleRate: Harness.fs)
        let fixed = FrequencyResponse(frequencies: grid, magnitudeDB: zip(m.calibrated.magnitudeDB, c.magnitudeDB).map { $0 + $1 })
            .smoothed(octaveFraction: Conformance.predictionSmoothing)
        let old = FrequencyResponse(frequencies: grid, magnitudeDB: zip(m.calibrated.smoothed(octaveFraction: Conformance.predictionSmoothing).magnitudeDB,
                                                                      c.magnitudeDB).map { $0 + $1 })
        let now = Conformance.maskedDeviation(fit.predicted.resampled(to: grid)!, re, band: fit.bandMin...300, excluding: [])!
        let alt = Conformance.maskedDeviation(fixed, re, band: fit.bandMin...300, excluding: [])!
        let was = Conformance.maskedDeviation(old, re, band: fit.bandMin...300, excluding: [])!
        let same = Conformance.maskedDeviation(fit.predicted.resampled(to: grid)!, fixed, band: fit.bandMin...20_000, excluding: [])!
        ConformanceReport.shared.note("Prediction smoothing order (boomySubwooferRoom, flat, ≤ 300 Hz, 1/12 oct)", [
            String(format: "FitResult.predicted      vs re-measured: RMS %.2f dB, max %.2f dB @ %.0f Hz", now.rms, now.maxAbs, now.maxAbsFrequency),
            String(format: "smooth(meas + corr.)     vs re-measured: RMS %.2f dB, max %.2f dB @ %.0f Hz", alt.rms, alt.maxAbs, alt.maxAbsFrequency),
            String(format: "old smooth(meas) + corr. vs re-measured: RMS %.2f dB, max %.2f dB @ %.0f Hz", was.rms, was.maxAbs, was.maxAbsFrequency),
        ])
        XCTAssertLessThan(same.maxAbs, 0.02, "FitResult.predicted is smooth(measurement + correction)")
        XCTAssertLessThan(now.maxAbs, 0.5)
        XCTAssertLessThanOrEqual(now.maxAbs, was.maxAbs)
    }
}

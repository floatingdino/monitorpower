import Foundation
import MPCore
import MPCurves
import MPFit
import MPMeasure
import MPProfile
import MPSim
import XCTest

/// Which IR window should room fitting use? (T08 found the then-default 500 ms half-Hann gate
/// smooths high-Q LF modes; T20 made the recommended Tukey gate MPMeasure's default.) For every room scenario and window option this measures, fits the `.room`
/// preset to a flat target, and scores against the sim's ground truth:
///
/// - `lf`: measured vs steady-state truth (incl. reverberant tail, mic removed), 20–300 Hz, 1/12 oct
///   — what the fitter sees vs what is really there in the modal region;
/// - `outcome`: *true* corrected response vs aligned target, 20–300 Hz, 1/6 oct, with the same
///   by-design exclusions as the matrix — what the listener actually gets;
/// - `predErr`: `FitResult.predicted` vs true corrected response, fit band ≤ 300 Hz, 1/12 oct — how
///   honest the UI's prediction is;
/// - `hf`: measured vs steady-state truth, 300 Hz–16 kHz, 1/3 oct (informational: above the
///   transition the fitter only makes broad cuts, and the "right" HF reference is debatable).
final class WindowingStudyTests: XCTestCase {
    struct Row: Codable {
        var scenario: String, window: String
        var lfRMS: Double, lfMax: Double
        var outcomeRMS: Double, outcomeMax: Double
        var predErrRMS: Double, predErrMax: Double
        var hfRMS: Double
        var verdict: String
    }

    static let scenarios: [SimScenario] = [.bookshelfSmallRoom, .boomySubwooferRoom, ConformanceScenarios.smallMonitorRoom,
                                           .noisyEnvironment]

    static func score(_ sc: SimScenario, _ w: Harness.Window) throws -> Row {
        let fs = Harness.fs
        let m = try Harness.cachedMeasurement(key: sc.name, sc.system, window: w)
        let grid = m.calibrated.frequencies
        let steady = sc.system.trueResponse(on: grid, sampleRate: fs, components: .withoutMicrophone)
        let steadyMag = FrequencyResponse(frequencies: grid, magnitudeDB: steady.magnitudeDB)
        func dev(_ a: FrequencyResponse, _ b: FrequencyResponse, _ band: ClosedRange<Double>, _ n: Int,
                 excluding: [ClosedRange<Double>] = []) -> Conformance.Dev {
            Conformance.maskedDeviation(a.smoothed(octaveFraction: n), b.smoothed(octaveFraction: n), band: band,
                                        excluding: excluding)!
        }
        let lf = dev(m.calibrated, steadyMag, 20...300, 12)
        let hf = dev(m.calibrated, steadyMag, 300...16_000, 3)

        let cfg = FitConfig.room
        let fit = PEQFitter.fit(measurement: m.calibrated, target: TargetCurve.flat.response(on: grid), config: cfg)
        let target = fit.alignedTarget.resampled(to: grid)!
        let trueCorr = sc.system.trueResponse(on: grid, sampleRate: fs, components: .withoutMicrophone,
                                              correction: fit.filters, preampDB: 0)
        let trueCorrMag = FrequencyResponse(frequencies: grid, magnitudeDB: trueCorr.magnitudeDB)
        // Exclusions from the *truth* (so every window is judged on the same regions).
        let excl = Conformance.exclusions(before: steadyMag.smoothed(octaveFraction: 6), target: target, config: cfg,
                                          fitBand: fit.band, measured: steadyMag,
                                          speakerCorner: Conformance.speakerCorner(sc.system, downDB: 1)).map(\.range)
        let outcome = Conformance.maskedDeviation(trueCorrMag.smoothed(octaveFraction: 6), target, band: 20...300,
                                                  excluding: excl)!
        let nulls = Conformance.exclusions(before: steadyMag.smoothed(octaveFraction: 6), target: target, config: cfg,
                                           fitBand: fit.band, measured: steadyMag, speakerCorner: nil)
            .filter { $0.reason == "null" }.map(\.range)
        let pred = Conformance.maskedDeviation(trueCorrMag.smoothed(octaveFraction: 12), fit.predicted,
                                               band: fit.bandMin...300, excluding: nulls)!
        return Row(scenario: sc.name, window: w.rawValue, lfRMS: lf.rms, lfMax: lf.maxAbs,
                   outcomeRMS: outcome.rms, outcomeMax: outcome.maxAbs, predErrRMS: pred.rms, predErrMax: pred.maxAbs,
                   hfRMS: hf.rms, verdict: "\(m.result.quality.verdict)")
    }

    func testWindowingOptionsForRoomFitting() throws {
        var jobs: [(SimScenario, Harness.Window)] = []
        for s in Self.scenarios { for w in Harness.Window.allCases { jobs.append((s, w)) } }
        var rows = [Row?](repeating: nil, count: jobs.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: jobs.count) { i in
            let r = try? Self.score(jobs[i].0, jobs[i].1)
            lock.lock(); rows[i] = r; lock.unlock()
        }
        let done = rows.compactMap { $0 }
        XCTAssertEqual(done.count, jobs.count, "some windowing jobs threw")

        var lines = [String(format: "%-20@ %-19@ %9@ %9@ %11@ %11@ %10@ %7@", "scenario" as NSString, "window" as NSString,
                            "lf rms" as NSString, "lf max" as NSString, "outcome rms" as NSString,
                            "outcome max" as NSString, "pred rms/max" as NSString, "hf rms" as NSString)]
        for r in done {
            lines.append(String(format: "%-20@ %-19@ %9.2f %9.2f %11.2f %11.2f %5.2f/%-4.2f %7.2f",
                                r.scenario as NSString, r.window as NSString, r.lfRMS, r.lfMax, r.outcomeRMS,
                                r.outcomeMax, r.predErrRMS, r.predErrMax, r.hfRMS))
        }
        // Mean over scenarios per window.
        for w in Harness.Window.allCases {
            let rs = done.filter { $0.window == w.rawValue }
            guard !rs.isEmpty else { continue }
            func mean(_ k: (Row) -> Double) -> Double { rs.map(k).reduce(0, +) / Double(rs.count) }
            lines.append(String(format: "%-20@ %-19@ %9.2f %9.2f %11.2f %11.2f %5.2f/%-4.2f %7.2f",
                                "MEAN" as NSString, w.rawValue as NSString, mean(\.lfRMS), mean(\.lfMax),
                                mean(\.outcomeRMS), mean(\.outcomeMax), mean(\.predErrRMS), mean(\.predErrMax), mean(\.hfRMS)))
        }
        ConformanceReport.shared.note("Windowing study (flat target, .room preset; dB)", lines)

        // The product window must beat the old half-Hann default on measurement accuracy in the modal region
        // and on prediction honesty, and must not lose on the true outcome by more than the fitter's
        // run-to-run sensitivity (single-seed outcomes move by ±0.3 dB with tiny input changes, see
        // ungated vs longTukeyGate on boomySubwooferRoom), so the recommendation stays backed by data.
        func meanOf(_ w: Harness.Window, _ k: (Row) -> Double) -> Double {
            let rs = done.filter { $0.window == w.rawValue }
            return rs.map(k).reduce(0, +) / Double(max(rs.count, 1))
        }
        let p = Harness.productWindow
        XCTAssertLessThanOrEqual(meanOf(p, \.outcomeRMS), meanOf(.halfHannGate, \.outcomeRMS) + 0.1)
        XCTAssertLessThanOrEqual(meanOf(p, \.predErrRMS), meanOf(.halfHannGate, \.predErrRMS))
        XCTAssertLessThan(meanOf(p, \.lfRMS), meanOf(.halfHannGate, \.lfRMS))
        XCTAssertLessThan(meanOf(p, \.lfMax), meanOf(.halfHannGate, \.lfMax))
    }
}

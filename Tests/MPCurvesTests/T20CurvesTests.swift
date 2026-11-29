import Foundation
import MPCore
import XCTest
@testable import MPCurves

/// T20: the private `LogInterpolator` was replaced by MPCore resampling. This is a verbatim copy of
/// the removed implementation, used as the reference: every public path that used it must give the
/// same numbers (to 1e-9 dB; the old code worked in log2 f, MPCore in ln f).
private struct RemovedLogInterpolator {
    let logF: [Double]
    let mag: [Double]
    let phase: [Double]?

    init(_ response: FrequencyResponse) {
        logF = response.frequencies.map { log2($0) }
        mag = response.magnitudeDB
        phase = response.phaseDeg
    }

    private func locate(_ frequency: Double) -> (Int, Double) {
        let n = logF.count
        guard frequency > 0 else { return (0, 0) }
        let x = log2(frequency)
        if n == 1 || x <= logF[0] { return (0, 0) }
        if x >= logF[n - 1] { return (n - 1, 0) }
        var lo = 0, hi = n - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if logF[mid] <= x { lo = mid } else { hi = mid }
        }
        let t = (x - logF[lo]) / (logF[hi] - logF[lo])
        return (lo, t)
    }

    private func value(_ ys: [Double], _ pos: (Int, Double)) -> Double {
        let (i, t) = pos
        if t == 0 { return ys[i] }
        return ys[i] + (ys[i + 1] - ys[i]) * t
    }

    func magnitude(at frequency: Double) -> Double { value(mag, locate(frequency)) }
    func phase(at frequency: Double) -> Double? { phase.map { value($0, locate(frequency)) } }
}

final class InterpolationConsolidationTests: XCTestCase {
    /// Deterministic pseudo-random tables, including wild phase jumps (> 180° between points) that
    /// unwrapping interpolation would treat differently.
    func tables() -> [FrequencyResponse] {
        var s: UInt64 = 0x9E3779B97F4A7C15
        func r() -> Double { s = s &* 6364136223846793005 &+ 1442695040888963407; return Double(s >> 11) / Double(1 << 53) }
        var out: [FrequencyResponse] = [FrequencyResponse(frequencies: [1000], magnitudeDB: [3], phaseDeg: [10])]
        for n in [2, 3, 17, 256] {
            var f = 10 + 20 * r()
            var fs: [Double] = [], m: [Double] = [], p: [Double] = []
            for _ in 0..<n { fs.append(f); m.append(20 * r() - 10); p.append(720 * r() - 360); f *= 1.01 + 3 * r() }
            out.append(FrequencyResponse(frequencies: fs, magnitudeDB: m, phaseDeg: p))
        }
        return out
    }

    func probes() -> [Double] {
        FrequencyGrid.logSpaced(fmin: 1, fmax: 100_000, pointsPerOctave: 37) + [5, 10, 1000, 19_999.5, 24_000]
    }

    func testTargetCurveLevelsUnchanged() {
        for t in tables() {
            let curve = TargetCurve(id: "x", displayName: "X", category: .custom, description: "", attribution: "",
                                    shape: .tabulated(t))
            let old = RemovedLogInterpolator(t)
            let grid = probes()
            let resp = curve.response(on: grid)
            for (i, f) in grid.enumerated() {
                XCTAssertEqual(curve.level(at: f), old.magnitude(at: f), accuracy: 1e-9, "level(at: \(f))")
                XCTAssertEqual(resp.magnitudeDB[i], old.magnitude(at: f), accuracy: 1e-9, "response(on:) at \(f)")
            }
            XCTAssertNil(resp.phaseDeg)
            // Non-positive frequency still gives the first value (old behaviour).
            XCTAssertEqual(curve.level(at: 0), old.magnitude(at: 0))
        }
    }

    func testMicCalibrationDeviationAndApplyUnchanged() {
        for t in tables() {
            let cal = MicCalibration(response: t)
            let old = RemovedLogInterpolator(t)
            let grid = probes()
            let meas = FrequencyResponse(frequencies: grid, magnitudeDB: grid.map { 70 + sin($0) },
                                         phaseDeg: grid.map { 90 * cos($0) })
            let applied = cal.apply(to: meas)
            for (i, f) in grid.enumerated() {
                XCTAssertEqual(cal.deviation(at: f), old.magnitude(at: f), accuracy: 1e-9)
                XCTAssertEqual(applied.magnitudeDB[i], meas.magnitudeDB[i] - old.magnitude(at: f), accuracy: 1e-9)
                XCTAssertEqual(applied.phaseDeg![i], meas.phaseDeg![i] - old.phase(at: f)!, accuracy: 1e-9,
                               "phase at \(f) (raw, not unwrapped)")
            }
            // Measurement without phase keeps none; calibration without phase passes it through.
            XCTAssertNil(cal.apply(to: FrequencyResponse(frequencies: grid, magnitudeDB: meas.magnitudeDB)).phaseDeg)
            let magOnly = MicCalibration(response: FrequencyResponse(frequencies: t.frequencies, magnitudeDB: t.magnitudeDB))
            XCTAssertEqual(magOnly.apply(to: meas).phaseDeg, meas.phaseDeg)
        }
    }

    func testBuiltInTabulatedTargetsUnchanged() {
        let grid = probes()
        for curve in TargetRegistry.builtIns {
            guard case .tabulated(let t) = curve.shape else { continue }
            let old = RemovedLogInterpolator(t)
            let resp = curve.response(on: grid)
            for (i, f) in grid.enumerated() { XCTAssertEqual(resp.magnitudeDB[i], old.magnitude(at: f), accuracy: 1e-9, curve.id) }
        }
    }
}

final class MeasurementImportTests: XCTestCase {
    let rew = """
    * Measurement data measured by REW V5.20.13
    * Freq(Hz) SPL(dB) Phase(degrees)
    20.000000 75.123 -45.20
    25.000000 76.000 -40.00
    1000.000000 80.000 10.5
    """

    func testREWExportBecomesMeasurementWithPhase() throws {
        let r = try ResponseFileParser.measurement(rew)
        XCTAssertEqual(r.frequencies, [20, 25, 1000])
        XCTAssertEqual(r.magnitudeDB, [75.123, 76, 80])
        XCTAssertEqual(r.phaseDeg ?? [], [-45.2, -40, 10.5])
        XCTAssertNil(try ResponseFileParser.measurement(rew, includePhase: false).phaseDeg)
        XCTAssertEqual(try ResponseFileParser.importedMeasurement(rew).format, .rew)
    }

    func testAutoEqCSVUsesRawColumn() throws {
        let r = try ResponseFileParser.measurement("frequency,raw,error,smoothed\n20,3.86,0.1,3.8\n40,3.89,0.1,3.81\n")
        XCTAssertEqual(r.frequencies, [20, 40])
        XCTAssertEqual(r.magnitudeDB, [3.86, 3.89])
        XCTAssertNil(r.phaseDeg)
    }

    func testGenericTableAndFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MPCurvesT20-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("m.csv")
        try "Frequency;Level\n1000;0,5\n100;-1,5\n".write(to: url, atomically: true, encoding: .utf8)
        let r = try ResponseFileParser.measurement(contentsOf: url)
        XCTAssertEqual(r.frequencies, [100, 1000])
        XCTAssertEqual(r.magnitudeDB, [-1.5, 0.5])
    }

    func testCalibrationFilesAndBadInputAreRejected() {
        let umik = "\"Sens Factor =-1.378dB, SERNO: 7001234\"\n20\t-1\n1000\t0\n"
        XCTAssertThrowsError(try ResponseFileParser.measurement(umik)) {
            XCTAssertEqual($0 as? MeasurementImportError, .calibrationFile(.miniDSP))
            XCTAssertNotNil(($0 as? LocalizedError)?.errorDescription)
        }
        XCTAssertThrowsError(try ResponseFileParser.measurement("20 1\nabc def\n")) {
            XCTAssertNotNil($0 as? ResponseFileParseError)
        }
        XCTAssertThrowsError(try ResponseFileParser.measurement(contentsOf: URL(fileURLWithPath: "/nonexistent/x.txt"))) {
            XCTAssertEqual(($0 as? ResponseFileParseError)?.code, .unreadable)
        }
    }
}

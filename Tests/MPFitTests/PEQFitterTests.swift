import Foundation
import MPCore
import XCTest
@testable import MPFit

// MARK: Helpers

let fs = 48_000.0
let measGrid = FrequencyGrid.logSpaced(fmin: 10, fmax: 24_000, pointsPerOctave: 96)

func flat(_ level: Double = 0, grid: [Double] = measGrid) -> FrequencyResponse {
    FrequencyResponse(frequencies: grid, magnitudeDB: [Double](repeating: level, count: grid.count))
}

/// `base` with the magnitude of a PEQ cascade added.
func shaped(_ filters: [PEQFilter], base: FrequencyResponse = flat()) -> FrequencyResponse {
    let c = FilterCascade.response(filters: filters, frequencies: base.frequencies, sampleRate: fs)
    return FrequencyResponse(frequencies: base.frequencies,
                             magnitudeDB: zip(base.magnitudeDB, c.magnitudeDB).map { $0 + $1 })
}

func pk(_ f: Double, _ g: Double, _ q: Double) -> PEQFilter { PEQFilter(kind: .peaking, frequency: f, gainDB: g, q: q) }

/// Gain of the fitted cascade (filters only, no preamp) at `f`.
func cascadeGain(_ r: FitResult, at f: Double) -> Double {
    20 * log10(FilterCascade.complexResponse(filters: r.filters, at: f, sampleRate: r.sampleRate).magnitude)
}

/// RMS of (measurement + correction filters) − target over `band`, on the raw (unsmoothed) data.
func residualRMS(_ r: FitResult, measurement: FrequencyResponse, target: FrequencyResponse,
                 band: ClosedRange<Double>) -> Double {
    let corrected = shaped(r.filters, base: measurement)
    return corrected.deviation(from: target.offset(by: r.targetOffsetDB), in: band)!.rms
}

let exactConfig = FitConfig(fmin: 20, fmax: 20_000, maxFilters: 8, maxBoostDB: 12, maxCutDB: 12,
                            minQ: 0.3, maxQ: 10, smoothing: .none, levelAlignment: .none,
                            stopResidualDB: 0.1)

final class PEQFitterTests: XCTestCase {

    // MARK: Inverse recovery

    func testRecoversInverseOfKnownCascades() {
        let cases: [[PEQFilter]] = [
            [pk(100, 6, 4), pk(1000, -4, 2), pk(5000, 3, 1.5)],
            [pk(60, -5, 3), pk(250, 4, 1), pk(2500, -6, 5), pk(9000, 3, 2)],
            [pk(40, 5, 2), pk(150, -8, 6), pk(700, 3, 1.2), pk(3000, -3, 3), pk(12_000, 4, 1.5)],
        ]
        for (n, filters) in cases.enumerated() {
            let meas = shaped(filters)
            let r = PEQFitter.fit(measurement: meas, target: flat(), config: exactConfig)
            let res = residualRMS(r, measurement: meas, target: flat(), band: 20...20_000)
            print("[T07] inverse case \(n + 1) (\(filters.count) bands): before \(String(format: "%.2f", r.before.rmsDB)) dB RMS, residual \(String(format: "%.3f", res)) dB RMS with \(r.filters.count) filters")
            XCTAssertLessThan(res, 0.5, "case \(n + 1)")
            XCTAssertLessThan(r.after.rmsDB, 0.5)
            XCTAssertLessThanOrEqual(r.filters.count, exactConfig.maxFilters)
            // Filters sorted by frequency.
            XCTAssertEqual(r.filters.map(\.frequency), r.filters.map(\.frequency).sorted())
        }
    }

    // MARK: Room: null + mode + roll-off

    func roomMeasurement() -> FrequencyResponse {
        shaped([
            PEQFilter(kind: .highPass, frequency: 35, gainDB: 0, q: 0.707),
            pk(60, 10, 5),       // room mode
            pk(120, -20, 8),     // deep narrow null
            pk(400, 2, 2), pk(2000, -1.5, 1.5),
        ], base: flat(75))
    }

    func testRoomDoesNotFillNullButCutsMode() {
        let meas = roomMeasurement()
        let r = PEQFitter.fit(measurement: meas, target: flat(), config: .room)
        let gMode = cascadeGain(r, at: 60), gNull = cascadeGain(r, at: 120), gLow = cascadeGain(r, at: 25)
        print("[T07] room: mode@60 \(String(format: "%.1f", gMode)) dB, null@120 \(String(format: "%+.2f", gNull)) dB, 25 Hz \(String(format: "%+.2f", gLow)) dB; before \(String(format: "%.2f", r.before.rmsDB)) after \(String(format: "%.2f", r.after.rmsDB)) dB RMS; \(r.filters.count) filters")
        print("[T07] room warnings: \(r.warnings)")
        XCTAssertLessThan(gMode, -7, "the +10 dB mode must be cut")
        XCTAssertLessThan(gNull, 1.0, "the narrow null must not be filled")
        XCTAssertLessThan(gLow, 1.0, "the roll-off must not be boosted")
        XCTAssertTrue(r.warnings.contains { $0.contains("falls off below") })
        XCTAssertTrue(r.warnings.contains { $0.contains("narrow dip") })
        // Mode region corrected to within a couple of dB.
        let modeErr = r.predicted.deviation(from: r.alignedTarget, in: 50...75)!
        XCTAssertLessThan(modeErr.maxAbs, 3)
        XCTAssertLessThan(r.after.rmsDB, r.before.rmsDB)
        // Room preset bounds.
        for f in r.filters {
            XCTAssertLessThanOrEqual(f.gainDB, FitConfig.room.maxBoostDB + 1e-9)
            XCTAssertGreaterThanOrEqual(f.gainDB, -FitConfig.room.maxCutDB - 1e-9)
        }
    }

    func testWideDipIsBoostedWhenNullProtectionAllows() {
        // A 1-octave-wide −5 dB dip is not a null: it should be boosted (up to max boost).
        let meas = shaped([pk(800, -5, 1.0)])
        var cfg = exactConfig
        cfg.nullProtection = NullProtection(maxWidthOctaves: 1.0 / 3, minDepthDB: 4)
        let r = PEQFitter.fit(measurement: meas, target: flat(), config: cfg)
        XCTAssertGreaterThan(cascadeGain(r, at: 800), 4)
        XCTAssertFalse(r.warnings.contains { $0.contains("narrow dip") })
    }

    // MARK: Constraints

    func testConstraintsEnforced() {
        let meas = shaped([pk(50, -9, 2), pk(130, 9, 12), pk(600, -8, 1), pk(2000, 7, 6), pk(7000, -6, 0.6),
                           pk(11_000, 8, 3)])
        let cfg = FitConfig(fmin: 100, fmax: 8000, maxFilters: 3, maxBoostDB: 3, maxCutDB: 5,
                            minQ: 0.7, maxQ: 4, smoothing: .none, levelAlignment: .none, stopResidualDB: 0.05)
        let r = PEQFitter.fit(measurement: meas, target: flat(), config: cfg)
        XCTAssertLessThanOrEqual(r.filters.count, 3)
        XCTAssertFalse(r.filters.isEmpty)
        for f in r.filters {
            XCTAssertEqual(f.kind, .peaking)
            XCTAssertLessThanOrEqual(f.gainDB, 3 + 1e-9)
            XCTAssertGreaterThanOrEqual(f.gainDB, -5 - 1e-9)
            XCTAssertGreaterThanOrEqual(f.q, 0.7 - 1e-9)
            XCTAssertLessThanOrEqual(f.q, 4 + 1e-9)
            XCTAssertGreaterThanOrEqual(f.frequency, 100 - 1e-6)
            XCTAssertLessThanOrEqual(f.frequency, 8000 + 1e-6)
        }
        XCTAssertEqual(r.bandMin, 100); XCTAssertEqual(r.bandMax, 8000)
        XCTAssertTrue(r.warnings.contains { $0.contains("remains with all 3 filters") })
    }

    func testTransitionLimitsGentleAbove() {
        let meas = shaped([pk(80, 8, 4), pk(1500, -5, 4), pk(3000, 6, 6), pk(6000, 4, 1)])
        let r = PEQFitter.fit(measurement: meas, target: flat(), config: .room)
        let tr = FitConfig.room.transition!
        XCTAssertTrue(r.filters.contains { $0.frequency < tr.frequency && $0.gainDB < -5 }, "the 80 Hz mode is cut")
        for f in r.filters where f.frequency > tr.frequency {
            XCTAssertLessThanOrEqual(f.q, tr.maxQ + 1e-9)
            XCTAssertLessThanOrEqual(f.gainDB, tr.maxBoostDB + 1e-9)
            XCTAssertGreaterThanOrEqual(f.gainDB, -tr.maxCutDB - 1e-9)
        }
    }

    func testTransitionNoneAbove() {
        let meas = shaped([pk(80, 8, 4), pk(1500, -5, 4), pk(3000, 6, 6)])
        var cfg = FitConfig.room
        cfg.transition = .none(above: 300)
        let r = PEQFitter.fit(measurement: meas, target: flat(), config: cfg)
        XCTAssertFalse(r.filters.isEmpty)
        for f in r.filters { XCTAssertLessThanOrEqual(f.frequency, 300 + 1e-6) }
        // Response above ~600 Hz essentially untouched.
        for f in [1000.0, 1500, 3000, 8000] { XCTAssertLessThan(abs(cascadeGain(r, at: f)), 1.0, "at \(f)") }
    }

    func testCutOnlyAndCutDominantAlignment() {
        let meas = shaped([pk(100, 6, 3), pk(500, -6, 2), pk(3000, 5, 2)])
        var cfg = exactConfig
        cfg.maxBoostDB = 0
        let r = PEQFitter.fit(measurement: meas, target: flat(), config: cfg)
        XCTAssertTrue(r.filters.allSatisfy { $0.gainDB <= 0 })
        XCTAssertEqual(r.preampDB, -cfg.preampMarginDB, accuracy: 0.01)

        cfg = exactConfig
        cfg.levelAlignment = .cutDominant(fmin: 20, fmax: 20_000, quantile: 0.95)
        let rc = PEQFitter.fit(measurement: meas, target: flat(), config: cfg)
        cfg.levelAlignment = .mean(fmin: 20, fmax: 20_000)
        let rm = PEQFitter.fit(measurement: meas, target: flat(), config: cfg)
        let boost = { (r: FitResult) in r.filters.filter { $0.gainDB > 0 }.reduce(0) { $0 + $1.gainDB } }
        XCTAssertLessThan(boost(rc), boost(rm))
        XCTAssertLessThan(rc.targetOffsetDB, rm.targetOffsetDB)
        // quantile 1: every point needs a cut or nothing, so the fit is (almost) boost-free.
        cfg.levelAlignment = .cutDominant(fmin: 20, fmax: 20_000, quantile: 1)
        let r1 = PEQFitter.fit(measurement: meas, target: flat(), config: cfg)
        XCTAssertLessThan(r1.maxCascadeGainDB, 0.5)
    }

    // MARK: Preamp / headroom

    func testPreampKeepsPeakBelowZeroWithMargin() throws {
        let meas = shaped([pk(200, -7, 1.5), pk(180, -2, 4), pk(4000, -5, 1), pk(9000, 4, 2)])
        var cfg = exactConfig
        cfg.preampMarginDB = 1
        let r = PEQFitter.fit(measurement: meas, target: flat(), config: cfg)
        XCTAssertTrue(r.filters.contains { $0.gainDB > 3 })
        let dense = FrequencyGrid.logSpaced(fmin: 2, fmax: 23_990, pointsPerOctave: 400)
        let c = FilterCascade.response(filters: r.filters, preampDB: r.preampDB, frequencies: dense, sampleRate: fs)
        let peak = c.magnitudeDB.max()!
        print("[T07] preamp \(String(format: "%.2f", r.preampDB)) dB, cascade max \(String(format: "%.2f", r.maxCascadeGainDB)) dB, peak with preamp \(String(format: "%.3f", peak)) dB")
        XCTAssertLessThanOrEqual(peak, -1 + 1e-3)
        XCTAssertEqual(peak, -1, accuracy: 0.05, "preamp should not be wastefully low")
        // Preamp = −(max(steady-state peak, full-scale sweep peak) + margin) (D2, T21).
        let sweep = try XCTUnwrap(r.sweepPeakDB)
        XCTAssertEqual(r.preampDB, -(max(r.maxCascadeGainDB, sweep) + 1), accuracy: 1e-9)
        XCTAssertEqual(r.steadyStatePreampDB ?? .nan, -(r.maxCascadeGainDB + 1), accuracy: 1e-9)
        XCTAssertEqual(PEQFitter.preamp(for: r.filters, sampleRate: fs, marginDB: 1), r.preampDB, accuracy: 1e-9)
        // Correction curve includes the preamp.
        XCTAssertLessThanOrEqual(r.correction.magnitudeDB.max()!, -1 + 1e-3)
    }

    func testTotalBoostLimit() {
        let meas = shaped([pk(300, -9, 0.8), pk(5000, -8, 1)])
        var cfg = exactConfig
        cfg.maxTotalBoostDB = 3
        let r = PEQFitter.fit(measurement: meas, target: flat(), config: cfg)
        XCTAssertLessThanOrEqual(r.maxCascadeGainDB, 3.02)
        XCTAssertGreaterThan(r.maxCascadeGainDB, 2)
        XCTAssertEqual(r.preampDB, -(max(r.maxCascadeGainDB, r.sweepPeakDB ?? -.infinity) + cfg.preampMarginDB), accuracy: 1e-9)
    }

    // MARK: Determinism

    func testDeterministic() throws {
        let meas = roomMeasurement()
        let a = PEQFitter.fit(measurement: meas, target: flat(), config: .room)
        let b = PEQFitter.fit(measurement: meas, target: flat(), config: .room)
        XCTAssertEqual(a, b)
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        XCTAssertEqual(try enc.encode(a), try enc.encode(b))
    }

    // MARK: Headphone

    func testHeadphonePresetWithShelves() {
        let target = shaped([PEQFilter(kind: .lowShelf, frequency: 105, gainDB: 6, q: 0.7),
                             PEQFilter(kind: .highShelf, frequency: 6000, gainDB: -3, q: 0.7)])
        let meas = shaped([PEQFilter(kind: .lowShelf, frequency: 120, gainDB: -7, q: 0.7),
                           PEQFilter(kind: .highShelf, frequency: 7000, gainDB: 5, q: 0.7),
                           pk(3000, 4, 2), pk(6000, -5, 4)], base: target.offset(by: 92))
        let r = PEQFitter.fit(measurement: meas, target: target, config: .headphone)
        let res = residualRMS(r, measurement: meas, target: target, band: 20...16_000)
        print("[T07] headphone: before \(String(format: "%.2f", r.before.rmsDB)) after \(String(format: "%.2f", r.after.rmsDB)) dB RMS (raw residual \(String(format: "%.2f", res))), \(r.filters.count) filters: \(r.filters.map { "\($0.kind.rawValue)@\(Int($0.frequency))" })")
        XCTAssertLessThan(r.after.rmsDB, 1.0)
        XCTAssertLessThan(res, 1.0)
        XCTAssertTrue(r.filters.contains { $0.kind == .lowShelf || $0.kind == .highShelf })
        XCTAssertGreaterThan(cascadeGain(r, at: 40), 4, "bass deficit boosted")
        XCTAssertLessThan(r.targetOffsetDB, 100); XCTAssertGreaterThan(r.targetOffsetDB, 85)
        for f in r.filters where f.kind != .peaking {
            XCTAssertGreaterThanOrEqual(f.q, FitConfig.headphone.shelfMinQ - 1e-9)
            XCTAssertLessThanOrEqual(f.q, FitConfig.headphone.shelfMaxQ + 1e-9)
        }
        XCTAssertEqual(r.before.octaveBands.count, r.after.octaveBands.count)
        XCTAssertFalse(r.after.octaveBands.isEmpty)
    }

    // MARK: Performance

    func testPerformanceTenBands() {
        let meas = shaped([pk(35, 6, 3), pk(55, -6, 5), pk(90, 8, 6), pk(160, -5, 4), pk(300, 4, 2),
                           pk(700, -4, 3), pk(1400, 3, 2), pk(3000, -5, 4), pk(6000, 4, 2), pk(10_000, -3, 1.5),
                           pk(14_000, 2, 3)])
        var cfg = exactConfig
        cfg.maxFilters = 10
        cfg.stopResidualDB = 0.01
        let start = Date()
        let r = PEQFitter.fit(measurement: meas, target: flat(), config: cfg)
        let elapsed = Date().timeIntervalSince(start)
        print("[T07] perf: \(r.filters.count) filters on 1/24-oct grid in \(String(format: "%.3f", elapsed)) s, after \(String(format: "%.2f", r.after.rmsDB)) dB RMS")
        XCTAssertEqual(r.filters.count, 10)
        // Shared CI runners are several times slower than a desk machine (2.2 s seen on GitHub's macOS runner).
        let bound = ProcessInfo.processInfo.environment["CI"] != nil ? 10.0 : 2.0
        XCTAssertLessThan(elapsed, bound, "debug-build bound (typically ~0.4 s); release is several times faster")
    }

    // MARK: Misc

    func testEmptyInputGivesWarning() {
        let r = PEQFitter.fit(measurement: FrequencyResponse(frequencies: [], magnitudeDB: []), target: flat(),
                              config: .room)
        XCTAssertTrue(r.filters.isEmpty)
        XCTAssertFalse(r.warnings.isEmpty)
    }

    func testBandLimitedByMeasurementRange() {
        let g = FrequencyGrid.logSpaced(fmin: 50, fmax: 10_000, pointsPerOctave: 48)
        let meas = shaped([pk(1000, 5, 2)], base: flat(grid: g))
        let r = PEQFitter.fit(measurement: meas, target: flat(), config: exactConfig)
        XCTAssertEqual(r.bandMin, 50); XCTAssertEqual(r.bandMax, 10_000)
        XCTAssertTrue(r.warnings.contains { $0.contains("correction band limited") })
    }

    func testCodableRoundTrip() throws {
        for cfg in [FitConfig.room, .headphone, exactConfig] {
            let data = try JSONEncoder().encode(cfg)
            XCTAssertEqual(try JSONDecoder().decode(FitConfig.self, from: data), cfg)
        }
        var c = exactConfig
        c.levelAlignment = .cutDominant(fmin: 100, fmax: 1000, quantile: 0.9)
        c.smoothing = .variable
        XCTAssertEqual(try JSONDecoder().decode(FitConfig.self, from: JSONEncoder().encode(c)), c)
        let r = PEQFitter.fit(measurement: shaped([pk(500, 4, 2)]), target: flat(), config: exactConfig)
        XCTAssertEqual(try JSONDecoder().decode(FitResult.self, from: JSONEncoder().encode(r)), r)
    }
}

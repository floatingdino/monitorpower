import Foundation
import MPCore
import XCTest
@testable import MPFit

/// T77: the fitter can use one broad tilt when the config allows it.
final class T77TiltFitTests: XCTestCase {
    let grid = FrequencyGrid.logSpaced(fmin: 10, fmax: 24_000, pointsPerOctave: 48)

    /// A response falling `dbPerOctave` straight through 1 kHz, plus optional filters.
    func sloped(_ dbPerOctave: Double, _ extra: [PEQFilter] = []) -> FrequencyResponse {
        let e = FilterCascade.response(filters: extra, frequencies: grid, sampleRate: 48_000).magnitudeDB
        return FrequencyResponse(frequencies: grid, magnitudeDB: grid.indices.map { dbPerOctave * log2(grid[$0] / 1_000) + e[$0] })
    }
    var flat: FrequencyResponse { FrequencyResponse(frequencies: grid, magnitudeDB: grid.map { _ in 0 }) }

    func config(tilt: Bool, maxFilters: Int = 6) -> FitConfig {
        var c = FitConfig(fmin: 20, fmax: 20_000, maxFilters: maxFilters, maxBoostDB: 6, maxCutDB: 12,
                          allowedKinds: tilt ? [.peaking, .tilt] : [.peaking], levelAlignment: .mean(fmin: 200, fmax: 5_000))
        c.maxTotalBoostDB = nil
        return c
    }

    func testFitterChoosesOneTiltForASlope() throws {
        let m = sloped(-0.8, [PEQFilter(kind: .peaking, frequency: 150, gainDB: 5, q: 4)])
        let with = PEQFitter.fit(measurement: m, target: flat, config: config(tilt: true))
        let tilts = with.filters.filter { $0.kind == .tilt }
        XCTAssertEqual(tilts.count, 1, "\(with.filters)")
        let t = try XCTUnwrap(tilts.first)
        XCTAssertGreaterThan(t.gainDB, 3, "a falling response needs a rising tilt")
        XCTAssertTrue(FitEngine.tiltQRange.contains(t.q))
        XCTAssertLessThanOrEqual(abs(t.gainDB) / 2, 6 + 1e-9, "half the tilt within the per-filter limits")
        XCTAssertTrue(with.filters.contains { $0.kind == .peaking && abs(log2($0.frequency / 150)) < 0.3 && $0.gainDB < 0 },
                      "the bass peak still gets its own cut")
        XCTAssertLessThan(with.after.rmsDB, 1.0)

        let without = PEQFitter.fit(measurement: m, target: flat, config: config(tilt: false))
        XCTAssertFalse(without.filters.contains { $0.kind == .tilt }, "off unless the config allows it")
        // With two filters a tilt + a cut beat two peaking filters at the slope.
        let two = PEQFitter.fit(measurement: m, target: flat, config: config(tilt: true, maxFilters: 2))
        let twoPeaking = PEQFitter.fit(measurement: m, target: flat, config: config(tilt: false, maxFilters: 2))
        XCTAssertEqual(two.filters.filter { $0.kind == .tilt }.count, 1, "\(two.filters)")
        XCTAssertLessThan(two.after.rmsDB, twoPeaking.after.rmsDB * 0.7, "\(two.after.rmsDB) vs \(twoPeaking.after.rmsDB)")

        // The summary names the tilt instead of a peak or dip at its pivot.
        let item = try XCTUnwrap(with.summary?.items.first { $0.kind == .tilted })
        XCTAssertTrue(item.text.contains("brighter"), item.text)
    }

    func testPresetsLeaveTiltOff() {
        XCTAssertFalse(FitConfig.room.allowedKinds.contains(.tilt))
        XCTAssertFalse(FitConfig.headphone.allowedKinds.contains(.tilt))
        XCTAssertFalse(FitConfig().allowedKinds.contains(.tilt))
    }

    /// Room preset + tilt: no boost above the transition, so the tilt may only darken (≤ 2 × the 3 dB cut there).
    func testTransitionLimitsBindTheHighSide() {
        var c = FitConfig.room
        c.allowedKinds.append(.tilt)
        let grid = FastGrid(FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 12), sampleRate: 48_000)
        let e = FitEngine(grid: grid, desired: [Double](repeating: 0, count: grid.count),
                          weights: [Double](repeating: 1, count: grid.count), config: c)
        let l = e.limits(kind: .tilt, frequency: 200)
        XCTAssertEqual(l.gainHi, 0)
        XCTAssertEqual(l.gainLo, -6)
        // A bright room (rising response) is fitted with a darkening tilt within that limit.
        let m = sloped(0.6)
        let fit = PEQFitter.fit(measurement: m, target: flat, config: c)
        for t in fit.filters where t.kind == .tilt { XCTAssertTrue(t.gainDB <= 0 && t.gainDB >= -6 - 1e-9, "\(t)") }
    }

    /// A falling-tilt boosts the bass: the total-boost limit scales it too.
    func testTotalBoostLimitScalesANegativeTilt() {
        var c = config(tilt: true, maxFilters: 1)
        c.allowedKinds = [.tilt]
        c.maxTotalBoostDB = 1
        let fit = PEQFitter.fit(measurement: sloped(0.8), target: flat, config: c)
        XCTAssertLessThanOrEqual(PEQFitter.maxGain(filters: fit.filters, sampleRate: 48_000).gainDB, 1.01)
        XCTAssertTrue(fit.filters.allSatisfy { $0.kind == .tilt && $0.gainDB < 0 }, "\(fit.filters)")
    }

    func testDeterministic() {
        let m = sloped(-0.5, [PEQFilter(kind: .peaking, frequency: 3_000, gainDB: -4, q: 2)])
        XCTAssertEqual(PEQFitter.fit(measurement: m, target: flat, config: config(tilt: true)).filters,
                       PEQFitter.fit(measurement: m, target: flat, config: config(tilt: true)).filters)
    }
}

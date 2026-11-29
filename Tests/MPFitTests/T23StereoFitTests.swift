import Foundation
import MPCore
import XCTest
@testable import MPFit

/// T23: left/right fits, level match and shared preamp.
final class T23StereoFitTests: XCTestCase {
    let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 48)

    func speaker(_ filters: [PEQFilter], offset: Double) -> FrequencyResponse {
        let r = FilterCascade.response(filters: filters, frequencies: grid, sampleRate: 48_000)
        return FrequencyResponse(frequencies: grid, magnitudeDB: r.magnitudeDB.map { $0 + offset })
    }

    var config: FitConfig {
        var c = FitConfig()
        c.fmin = 40; c.fmax = 16_000; c.maxFilters = 6
        return c
    }

    func flat(_ f: [Double]) -> FrequencyResponse { FrequencyResponse(frequencies: f, magnitudeDB: f.map { _ in 0 }) }

    func testSeparateFitsEachChannelAndLevelMatches() {
        let left = speaker([PEQFilter(kind: .peaking, frequency: 150, gainDB: 6, q: 3)], offset: 2)
        let right = speaker([PEQFilter(kind: .peaking, frequency: 8000, gainDB: 5, q: 2)], offset: 0)
        let r = StereoFit.fit(left: left, right: right, target: flat, config: config)
        XCTAssertEqual(r.mode, .separate)
        XCTAssertFalse(r.isLinked)
        XCTAssertTrue(r.left.filters.contains { abs($0.frequency - 150) < 30 && $0.gainDB < -3 }, "\(r.left.filters)")
        XCTAssertTrue(r.right.filters.contains { abs($0.frequency - 8000) < 1600 && $0.gainDB < -3 }, "\(r.right.filters)")
        XCTAssertEqual(r.measuredLevelDifferenceDB, 2, accuracy: 0.3, "left is 2 dB louder in the mid band")
        XCTAssertEqual(r.correctedLevelDifferenceDB, 2, accuracy: 0.6)
        XCTAssertEqual(r.rightTrimDB, 0)
        XCTAssertEqual(r.leftTrimDB, r.correctedLevelDifferenceDB, accuracy: 1e-9)
        // Shared headroom: neither channel above its own fit's preamp; trim difference preserved.
        XCTAssertLessThanOrEqual(r.leftPreampDB, r.left.preampDB + 1e-9)
        XCTAssertLessThanOrEqual(r.rightPreampDB, r.right.preampDB + 1e-9)
        XCTAssertEqual(r.rightPreampDB - r.leftPreampDB, r.leftTrimDB - r.rightTrimDB, accuracy: 1e-9)
        XCTAssertLessThanOrEqual(r.sharedHeadroomDB, 0)
        XCTAssertEqual(r.sharedHeadroomDB, min(r.left.preampDB + r.leftTrimDB, r.right.preampDB + r.rightTrimDB, 0), accuracy: 1e-9)
    }

    func testLinkedUsesOneCorrectionFromTheAverage() {
        let left = speaker([PEQFilter(kind: .peaking, frequency: 200, gainDB: 6, q: 3)], offset: 0)
        let right = speaker([PEQFilter(kind: .peaking, frequency: 200, gainDB: 4, q: 3)], offset: -1)
        let r = StereoFit.fit(left: left, right: right, target: flat, config: config,
                              options: StereoFit.Options(mode: .linked))
        XCTAssertEqual(r.left.filters, r.right.filters)
        XCTAssertTrue(r.left.filters.contains { abs($0.frequency - 200) < 40 && $0.gainDB < -3 })
        XCTAssertEqual(r.measuredLevelDifferenceDB, 1, accuracy: 0.3)
        XCTAssertGreaterThan(r.leftTrimDB, 0.5, "left still trimmed to match")
        XCTAssertFalse(r.isLinked, "preamps differ by the trim")
        let noMatch = StereoFit.fit(left: left, right: right, target: flat, config: config,
                                    options: StereoFit.Options(mode: .linked, levelMatch: false))
        XCTAssertTrue(noMatch.isLinked)
        XCTAssertEqual(noMatch.leftTrimDB + noMatch.rightTrimDB, 0)
    }

    func testAverageAlignsLevelsBeforePowerAveraging() {
        let a = FrequencyResponse(frequencies: grid, magnitudeDB: grid.map { _ in 0 })
        let b = FrequencyResponse(frequencies: grid, magnitudeDB: grid.map { $0 > 5000 ? -6 : -10 })
        let avg = StereoFit.average(a, b, alignIn: 300...3000)
        XCTAssertEqual(avg.magnitude(at: 1000) ?? 99, 0, accuracy: 1e-6)
        XCTAssertEqual(avg.magnitude(at: 10_000) ?? 99, 10 * log10((1 + pow(10, 0.4)) / 2), accuracy: 1e-6)
    }
}

import Foundation
import MPCore
import XCTest
@testable import MPMeasure

/// T34: position layout and the per-position consistency check on synthetic curves.
final class T34MultiPositionTests: XCTestCase {
    private let grid = ResponseExtractor.logFrequencies(from: 20, to: 20_000, pointsPerOctave: 48)

    /// A smooth "room" response with optional bumps (log-Gaussian, dB) and a high-frequency shelf.
    private func curve(level: Double = 0, bumps: [(f: Double, db: Double, octaves: Double)] = [],
                       shelfAbove: Double? = nil, shelfDB: Double = 0) -> FrequencyResponse {
        let base: [(f: Double, db: Double, octaves: Double)] = [(55, 8, 0.3), (140, -6, 0.4), (2500, 2, 1)]
        let mags = grid.map { f -> Double in
            var m = level
            for b in base + bumps { let x = log2(f / b.f) / b.octaves; m += b.db * exp(-x * x) }
            if let s = shelfAbove { m += shelfDB / (1 + pow(s / f, 4)) }
            return m
        }
        return FrequencyResponse(frequencies: grid, magnitudeDB: mags)
    }

    func testLayoutCentreFirstAndSpacing() {
        XCTAssertEqual(MeasurementSpotLayout.offeredCounts, [1, 3, 5, 9])
        let one = MeasurementSpotLayout.spots(count: 1)
        XCTAssertEqual(one, [MeasurementSpot(number: 1, x: 0, y: 0, name: "centre")])
        let three = MeasurementSpotLayout.spots(count: 3)
        XCTAssertEqual(three.map(\.name), ["centre", "left", "right"])
        XCTAssertEqual(three.map(\.x), [0, -40, 40])
        let five = MeasurementSpotLayout.spots(count: 5)
        XCTAssertEqual(five.map(\.name), ["centre", "left", "right", "front", "behind"])
        let nine = MeasurementSpotLayout.spots(count: 9, spacingCM: 50)
        XCTAssertEqual(nine.map(\.number), Array(1...9))
        XCTAssertEqual(Set(nine.map { "\($0.x),\($0.y)" }).count, 9, "a 3 × 3 grid, no duplicates")
        XCTAssertEqual(nine.map { max(abs($0.x), abs($0.y)) }.max(), 50)
        // Clamping.
        XCTAssertEqual(MeasurementSpotLayout.spots(count: 0).count, 1)
        XCTAssertEqual(MeasurementSpotLayout.spots(count: 20).count, 9)
        XCTAssertEqual(MeasurementSpotLayout.spots(count: 3, spacingCM: 100)[1].x, -50)
        XCTAssertEqual(MeasurementSpotLayout.spots(count: 3, spacingCM: 5)[1].x, -30)
    }

    func testIdenticalPositionsAreConsistentAndLevelOffsetsIgnored() {
        let r = curve()
        let checks = PositionConsistency.check([r, curve(level: 4), curve(level: -3)])
        XCTAssertEqual(checks.count, 3)
        for c in checks {
            XCTAssertFalse(c.trebleFlagged); XCTAssertFalse(c.bassDiffers)
            XCTAssertLessThan(abs(c.trebleDeviationDB), 0.01, "a closer spot is just louder: aligned away")
            XCTAssertLessThan(abs(c.bassDeviationDB), 0.01)
        }
        XCTAssertEqual(checks.map(\.index), [0, 1, 2])
    }

    func testFewerThanTwoPositionsGiveNothing() {
        XCTAssertTrue(PositionConsistency.check([]).isEmpty)
        XCTAssertTrue(PositionConsistency.check([curve()]).isEmpty)
    }

    func testTrebleSpreadIsFlaggedBassSpreadIsNoted() {
        let centre = curve()
        let bassy = curve(bumps: [(70, 12, 0.25)])                 // a room mode at this spot: normal
        let tilted = curve(shelfAbove: 5000, shelfDB: -10)           // mic pointed differently: flagged
        let other = curve(bumps: [(300, 1.5, 0.5)])
        let checks = PositionConsistency.check([centre, bassy, tilted, other])
        XCTAssertEqual(checks.count, 4)

        let b = checks[1]
        XCTAssertTrue(b.bassDiffers, "\(b)")
        XCTAssertFalse(b.trebleFlagged, "\(b)")
        XCTAssertEqual(b.bassFrequency, 70, accuracy: 10)
        XCTAssertGreaterThan(b.bassDeviationDB, 6)
        XCTAssertLessThan(b.bassFrequency, PositionConsistency.splitHz)

        let t = checks[2]
        XCTAssertTrue(t.trebleFlagged, "\(t)")
        XCTAssertLessThan(t.trebleDeviationDB, -6, "quieter treble than the others")
        XCTAssertGreaterThan(t.trebleFrequency, 5000)
        XCTAssertLessThanOrEqual(t.trebleFrequency, PositionConsistency.upperLimitHz)

        XCTAssertFalse(checks[0].trebleFlagged, "one outlier among four doesn't flag the others (\(checks[0]))")
        XCTAssertFalse(checks[3].trebleFlagged)
    }

    func testThresholdIsStrictlyAboveSixDB() {
        // Two positions: each differs from the other by the full shelf.
        let a = curve(), b5 = curve(shelfAbove: 4000, shelfDB: -5.5), b7 = curve(shelfAbove: 4000, shelfDB: -7)
        XCTAssertFalse(PositionConsistency.check([a, b5]).contains { $0.trebleFlagged })
        let c = PositionConsistency.check([a, b7])
        XCTAssertTrue(c.allSatisfy(\.trebleFlagged), "with two positions both are flagged: they disagree")
        XCTAssertEqual(c[0].trebleDeviationDB, -c[1].trebleDeviationDB, accuracy: 1e-9)
    }

    func testBandLimitsTheComparison() {
        // A treble difference above 12 kHz only (e.g. outside the usable range) isn't flagged when the band stops below it.
        let a = curve(), b = curve(shelfAbove: 14_000, shelfDB: -14)
        XCTAssertTrue(PositionConsistency.check([a, b]).contains { $0.trebleFlagged })
        XCTAssertFalse(PositionConsistency.check([a, b], band: 30...9000).contains { $0.trebleFlagged })
    }
}

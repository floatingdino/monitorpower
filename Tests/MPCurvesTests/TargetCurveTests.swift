import MPCore
import XCTest
@testable import MPCurves

/// Log grid helper local to tests (MPCore grid helpers are owned by T01).
func logGrid(_ lo: Double = 20, _ hi: Double = 20000, perOctave: Int = 12) -> [Double] {
    let n = Int((log2(hi / lo) * Double(perOctave)).rounded())
    return (0...n).map { lo * pow(2, Double($0) / Double(perOctave)) }
}

final class TargetCurveTests: XCTestCase {
    func testFlatIsZeroEverywhere() {
        let r = TargetCurve.flat.response(on: logGrid(10, 40000))
        XCTAssertTrue(r.magnitudeDB.allSatisfy { $0 == 0 })
        XCTAssertNil(r.phaseDeg)
        XCTAssertEqual(TargetCurve.flat.level(at: 1234), 0)
    }

    func testTiltSlopeIsExact() {
        let p = RoomTargetParameters(tiltDBPerOctave: -1.25, tiltPivotHz: 1000)
        XCTAssertEqual(p.level(at: 1000), 0, accuracy: 1e-12)
        XCTAssertEqual(p.level(at: 2000), -1.25, accuracy: 1e-12)
        XCTAssertEqual(p.level(at: 250), 2.5, accuracy: 1e-12)
        let g = logGrid(20, 20000, perOctave: 3)
        let r = TargetCurve.room(p, id: "t", displayName: "t").response(on: g)
        for i in 1..<g.count {
            let slope = (r.magnitudeDB[i] - r.magnitudeDB[i - 1]) / log2(g[i] / g[i - 1])
            XCTAssertEqual(slope, -1.25, accuracy: 1e-9)
        }
    }

    func testBassShelfShape() {
        let p = RoomTargetParameters(bassShelfGainDB: 6, bassShelfCornerHz: 120)
        XCTAssertEqual(p.level(at: 120), 3, accuracy: 1e-12, "half gain at corner")
        XCTAssertEqual(p.level(at: 5), 6, accuracy: 0.02, "full gain well below corner")
        XCTAssertEqual(p.level(at: 20000), 0, accuracy: 0.001, "no effect at HF")
    }

    func testHarmanStylePresetLevels() {
        let p = RoomTargetParameters.harmanInRoomApprox
        // shelf 4 dB @100 Hz, tilt -0.8 dB/oct pivot 1 kHz
        XCTAssertEqual(p.shelfLevel(at: 20), 4 / 1.04, accuracy: 1e-12)
        XCTAssertEqual(p.level(at: 20), 4 / 1.04 - 0.8 * log2(0.02), accuracy: 1e-12)
        XCTAssertEqual(p.level(at: 20), 8.36, accuracy: 0.01)
        XCTAssertEqual(p.level(at: 1000), 0.04, accuracy: 0.001)
        XCTAssertEqual(p.level(at: 20000), -3.457, accuracy: 0.001)
        // Bass region is several dB above the midrange.
        XCTAssertGreaterThan(p.level(at: 40) - p.level(at: 1000), 5)
        XCTAssertTrue(TargetCurve.harmanInRoom.isApproximation)
    }

    func testBK1974Preset() {
        let c = TargetCurve.bk1974
        XCTAssertEqual(c.level(at: 50), 0, accuracy: 1e-12)
        XCTAssertEqual(c.level(at: 1000), 0, accuracy: 1e-12)
        XCTAssertEqual(c.level(at: 2000), -1, accuracy: 1e-12)
        XCTAssertEqual(c.level(at: 20000), -log2(20), accuracy: 1e-12)
    }

    func testXCurve() {
        let c = TargetCurve.xCurve
        XCTAssertEqual(c.category, .cinema)
        XCTAssertEqual(c.level(at: 100), 0)
        XCTAssertEqual(c.level(at: 2000), 0, accuracy: 1e-12)
        XCTAssertEqual(c.level(at: 4000), -3, accuracy: 1e-12)
        XCTAssertEqual(c.level(at: 10000), -3 * log2(5), accuracy: 1e-12)
        XCTAssertEqual(c.level(at: 20000), -3 * log2(5) - 6, accuracy: 1e-12)
    }

    func testHarmanHeadphoneTablesLoadAndMatchPublishedShape() {
        let oe = TargetCurve.harmanOverEar2018
        let ie = TargetCurve.harmanInEar2019
        XCTAssertEqual(oe.category, .headphoneOverEar)
        XCTAssertEqual(ie.category, .headphoneInEar)
        XCTAssertFalse(oe.isApproximation)
        guard case .tabulated(let t) = oe.shape else { return XCTFail("expected tabulated") }
        XCTAssertEqual(t.count, 695)
        XCTAssertEqual(t.frequencies.first, 20)
        // Values from the AutoEq CSV.
        XCTAssertEqual(oe.level(at: 20), 3.86, accuracy: 1e-9)
        XCTAssertEqual(ie.level(at: 20), 7.61, accuracy: 1e-9)
        XCTAssertEqual(oe.level(at: 1000), 0, accuracy: 0.05)
        XCTAssertEqual(ie.level(at: 1000), 0, accuracy: 0.05)
        // Ear-gain peak around 3 kHz.
        XCTAssertEqual(oe.level(at: 3013.02), 8.33, accuracy: 1e-9)
        XCTAssertEqual(ie.level(at: 3013.02), 9.32, accuracy: 1e-9)
        // Held flat outside the table.
        XCTAssertEqual(oe.level(at: 5), 3.86, accuracy: 1e-9)
        XCTAssertEqual(oe.level(at: 24000), -22.92, accuracy: 1e-9)
    }

    func testTabulatedInterpolatesInLogFrequency() {
        let c = TargetCurve(
            id: "x", displayName: "x", category: .custom,
            shape: .tabulated(FrequencyResponse(frequencies: [100, 400], magnitudeDB: [0, 6])))
        XCTAssertEqual(c.level(at: 200), 3, accuracy: 1e-12) // geometric midpoint
        XCTAssertEqual(c.level(at: 50), 0)
        XCTAssertEqual(c.level(at: 1000), 6)
        let r = c.response(on: [50, 100, 200, 400, 800])
        for (a, b) in zip(r.magnitudeDB, [0.0, 0, 3, 6, 6]) { XCTAssertEqual(a, b, accuracy: 1e-12) }
    }

    func testCodableRoundTrip() throws {
        for c in TargetCurve.builtIns {
            let data = try JSONEncoder().encode(c)
            XCTAssertEqual(try JSONDecoder().decode(TargetCurve.self, from: data), c)
        }
    }

    func testRegistry() throws {
        var reg = TargetRegistry()
        let builtInCount = TargetCurve.builtIns.count
        XCTAssertEqual(reg.all.count, builtInCount)
        XCTAssertEqual(Set(reg.all.map(\.id)).count, builtInCount, "ids unique")
        XCTAssertEqual(reg.curve(id: "flat"), .flat)
        XCTAssertEqual(reg.curve(id: "headphone.harman-ie-2019")?.displayName, "Harman in-ear 2019")
        XCTAssertNil(reg.curve(id: "nope"))
        XCTAssertEqual(reg.curves(in: .room).map(\.id), ["flat", "room.mp-near-field", "room.mp-far-field", "room.harman-style", "room.bk-1974"])

        let custom = try TargetCurve.parse("20 1\n20000 -1\n", id: "custom.mine", displayName: "Mine")
        try reg.register(custom)
        XCTAssertEqual(reg.curve(id: "custom.mine"), custom)
        XCTAssertEqual(reg.curves(in: .custom).count, 1)

        var renamed = custom
        renamed.displayName = "Mine v2"
        try reg.register(renamed)
        XCTAssertEqual(reg.all.count, builtInCount + 1, "same id replaces")
        XCTAssertEqual(reg.curve(id: "custom.mine")?.displayName, "Mine v2")

        var clash = custom
        clash.id = "flat"
        XCTAssertThrowsError(try reg.register(clash)) {
            XCTAssertEqual($0 as? TargetRegistryError, .builtInConflict(id: "flat"))
        }
        XCTAssertNil(reg.remove(id: "flat"))
        XCTAssertEqual(reg.remove(id: "custom.mine")?.id, "custom.mine")
        XCTAssertEqual(reg.all.count, builtInCount)
        XCTAssertTrue(TargetRegistry(includeBuiltIns: false).all.isEmpty)
    }
}

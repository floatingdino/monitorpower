import MPCore
import XCTest
@testable import MPCurves

/// T78: MonitorPower's own targets, computed from physical models. The model tests check each piece against the
/// physics it claims (limits, closed forms, published magnitudes); the curve tests check the shipped targets.
final class T78ModelledTargetTests: XCTestCase {
    // MARK: Rigid sphere

    func testSphereLimits() {
        XCTAssertEqual(RigidSphereHead.level(frequency: 20, incidenceDegrees: 0), 0, accuracy: 0.05, "no diffraction at low ka")
        XCTAssertEqual(RigidSphereHead.level(frequency: 20_000, incidenceDegrees: 0), 6, accuracy: 0.3, "pressure doubling facing the source")
        XCTAssertLessThan(RigidSphereHead.level(frequency: 20_000, incidenceDegrees: 150), -3, "shadowed side")
        XCTAssertEqual(RigidSphereHead.diffuseFieldLevel(frequency: 20), 0, accuracy: 0.05)
        XCTAssertEqual(RigidSphereHead.diffuseFieldLevel(frequency: 20_000), 3, accuracy: 0.3, "random incidence → +3 dB")
    }

    /// The closed form Σ(2m+1)/|h_m'|² / μ⁴ must equal the numerical average of |H(θ)|² over the sphere.
    func testDiffuseClosedFormMatchesNumericalAverage() {
        for f in [700.0, 3_000, 9_000] {
            let n = 1_440
            var sum = 0.0
            for i in 0..<n {
                let t = (Double(i) + 0.5) / Double(n) * .pi
                let h = RigidSphereHead.pressure(frequency: f, incidenceDegrees: t * 180 / .pi).magnitude
                sum += h * h * sin(t) * (.pi / Double(n)) / 2
            }
            XCTAssertEqual(10 * log10(sum), RigidSphereHead.diffuseFieldLevel(frequency: f), accuracy: 0.01, "\(f) Hz")
        }
    }

    // MARK: Ear

    func testEarCanalQuarterWaveResonance() {
        let canal = EarCanalModel.average
        let fs = stride(from: 1_500.0, through: 4_500, by: 25).map { $0 }
        let peak = fs.max { canal.level(frequency: $0) < canal.level(frequency: $1) }!
        XCTAssertEqual(peak, 2_700, accuracy: 300, "open-canal resonance ≈ c / 4(L + end correction)")
        XCTAssertEqual(canal.level(frequency: peak), 11, accuracy: 2.5, "canal gain at resonance")
        XCTAssertEqual(canal.level(frequency: 50), 0, accuracy: 0.1, "no gain at low frequency")
    }

    func testPinnaIsTransparentAwayFromItsModes() {
        XCTAssertEqual(PinnaModel.average.level(frequency: 100), 0, accuracy: 0.2)
        XCTAssertGreaterThan(PinnaModel.average.level(frequency: 5_000), 6, "concha resonance")
    }

    func testDiffuseFieldEardrumShape() {
        let df = TargetCurve.monitorPowerDiffuseFieldOverEar
        let band = stride(from: 2_000.0, through: 4_000, by: 50).map { $0 }
        let peak = band.max { df.level(at: $0) < df.level(at: $1) }!
        XCTAssertEqual(peak, 2_900, accuracy: 500)
        XCTAssertEqual(df.level(at: peak), 12, accuracy: 3, "DRP diffuse-field peak relative to 1 kHz")
        XCTAssertEqual(df.level(at: 100), df.level(at: 30), accuracy: 0.3, "flat bass: no preference shelf")
    }

    // MARK: Loudspeaker and room

    func testTwoWayDirectivityRises() {
        let s = LoudspeakerDirectivityModel.typicalTwoWay
        XCTAssertEqual(s.directivityIndex(frequency: 40), 0, accuracy: 0.3, "omni at low frequency")
        XCTAssertEqual(s.directivityIndex(frequency: 2_000), 5.5, accuracy: 2)
        XCTAssertEqual(s.directivityIndex(frequency: 16_000), 8, accuracy: 2)
    }

    func testBoundaryGainLimits() {
        let r = RoomModel(volume: 50, midReverbTime: 0.4, lowReverbTime: 0.4, reverbTransitionHz: 100, boundaryDistances: [0.5, 1])
        XCTAssertEqual(r.boundaryPowerGain(frequency: 1), 4, accuracy: 0.01, "source + 3 images in a corner")
        XCTAssertEqual(r.boundaryPowerGain(frequency: 5_000), 1, accuracy: 0.05)
    }

    func testFarFieldTiltsMoreThanNearField() {
        let near = TargetCurve.monitorPowerNearField, far = TargetCurve.monitorPowerFarField
        XCTAssertLessThan(far.level(at: 16_000), near.level(at: 16_000) - 1.5, "more reflected sound → darker")
        XCTAssertGreaterThan(far.level(at: 30), near.level(at: 30), "more room gain")
        let slope = far.level(at: 16_000) / log2(16_000 / 1_000)
        XCTAssertEqual(slope, -1.1, accuracy: 0.6, "in-room slope above 1 kHz of a good speaker (≈ −1 dB/oct)")
    }

    // MARK: The shipped curves

    func testOriginalsAreWellFormed() {
        let all = TargetCurve.monitorPowerOriginals
        XCTAssertEqual(Set(all.map(\.id)).count, all.count)
        for t in all {
            XCTAssertFalse(t.isApproximation, t.id)
            XCTAssertTrue(t.attribution.hasPrefix("MonitorPower original"), t.id)
            XCTAssertEqual(t.level(at: 1_000), 0, accuracy: 1e-6, "\(t.id) normalised at 1 kHz")
            guard case .tabulated(let r) = t.shape else { return XCTFail("\(t.id) is tabulated") }
            XCTAssertTrue(r.magnitudeDB.allSatisfy(\.isFinite), t.id)
            for i in 1..<r.count {
                // 1/24-octave steps: gentle everywhere, steeper only in the last octave where the ear itself rolls off.
                let limit = r.frequencies[i] > 12_000 ? 2.0 : 1.0
                XCTAssertLessThan(abs(r.magnitudeDB[i] - r.magnitudeDB[i - 1]), limit, "\(t.id) is smooth near \(r.frequencies[i]) Hz")
            }
        }
    }

    func testPreferenceTargetsAddBassOnly() {
        let flat = TargetCurve.monitorPowerRoomEquivalentOverEar
        let oe = TargetCurve.monitorPowerOverEar, ie = TargetCurve.monitorPowerInEar
        XCTAssertGreaterThan(ie.level(at: 30) - flat.level(at: 30), oe.level(at: 30) - flat.level(at: 30), "in-ear gets more bass")
        XCTAssertGreaterThan(oe.level(at: 30), flat.level(at: 30) + 1)
        for f in [2_000.0, 3_000, 5_000] {
            XCTAssertEqual(oe.level(at: f), flat.level(at: f), accuracy: 0.5, "\(f) Hz")
        }
        XCTAssertEqual(TargetCurve.monitorPowerRoomEquivalentInEar.shape, flat.shape, "same eardrum pressure in-ear and over-ear")
    }

    func testOriginalsAreBuiltIns() {
        let ids = Set(TargetCurve.builtIns.map(\.id))
        XCTAssertTrue(TargetCurve.monitorPowerOriginals.allSatisfy { ids.contains($0.id) })
        XCTAssertEqual(TargetCurve.availableBuiltIns().targets.map(\.id), TargetCurve.builtIns.map(\.id))
    }

    func testCodableRoundTrip() throws {
        let t = TargetCurve.monitorPowerFarField
        XCTAssertEqual(try JSONDecoder().decode(TargetCurve.self, from: JSONEncoder().encode(t)), t)
        let m = TargetCurve.inEarModel
        XCTAssertEqual(try JSONDecoder().decode(HeadphoneTargetModel.self, from: JSONEncoder().encode(m)), m)
    }
}

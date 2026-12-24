import Foundation
import RTCore
import XCTest
@testable import RTFit

/// SB5: sub level / delay / polarity from timing-referenced measurements.
final class SB5SubwooferAlignmentTests: XCTestCase {
    let fs = 48_000.0
    let grid = FrequencyGrid.logSpaced(fmin: 10, fmax: 2_000, pointsPerOctave: 48)

    /// A synthetic measurement: `filters` (speaker roll-offs, room modes) × gain × an arrival delay × polarity.
    private func measured(delayMS: Double, gainDB: Double = 0, inverted: Bool = false,
                          filters: [PEQFilter] = []) -> FrequencyResponse {
        var mag: [Double] = [], ph: [Double] = []
        for f in grid {
            var h = FilterCascade.complexResponse(filters: filters, preampDB: gainDB, at: f, sampleRate: fs)
            let w = -2 * Double.pi * f * delayMS / 1000
            h = h * Complex(re: cos(w), im: sin(w))
            if inverted { h = h * -1 }
            mag.append(20 * log10(h.magnitude)); ph.append(h.phase * 180 / .pi)
        }
        return FrequencyResponse(frequencies: grid, magnitudeDB: mag, phaseDeg: ph)
    }

    func testFindsTheDelayThatAlignsAFarSub() throws {
        // Sub 1.5 ms farther than the mains → delay the mains by 1.5 ms.
        let r = try SubwooferAlignment.solve(mains: measured(delayMS: 3.0), sub: measured(delayMS: 4.5))
        XCTAssertEqual(r.relativeDelayMS, -1.5, accuracy: 0.021)
        XCTAssertEqual(r.mainsDelayMS, 1.5, accuracy: 0.021)
        XCTAssertEqual(r.subDelayMS, 0)
        XCTAssertFalse(r.inverted)
        XCTAssertLessThan(r.lossDB, 0.01)
        XCTAssertEqual(r.levelDB, 0, accuracy: 0.01)
        XCTAssertTrue(r.warnings.isEmpty, "\(r.warnings)")
        for (f, m) in zip(r.predictedSum.frequencies, r.predictedSum.magnitudeDB) where f >= 20 && f <= 1_000 {
            XCTAssertEqual(m, 0, accuracy: 0.05, "flat sum at \(f) Hz")
        }
    }

    func testNearSubGetsTheDelayAndAnInvertedSubIsFlipped() throws {
        let r = try SubwooferAlignment.solve(mains: measured(delayMS: 4.0), sub: measured(delayMS: 1.8, inverted: true))
        XCTAssertEqual(r.relativeDelayMS, 2.2, accuracy: 0.021)
        XCTAssertEqual(r.subDelayMS, 2.2, accuracy: 0.021)
        XCTAssertTrue(r.inverted, "an inverted sub is put back in phase")
        XCTAssertGreaterThan(r.otherPolarityLossDB, r.lossDB + 0.3, "the other polarity is clearly worse")
    }

    func testSecondOrderCrossoverWantsTheSubInverted() throws {
        let opts = SubwooferAlignment.Options(crossover: Crossover(frequency: 100, slope: .lr2))
        let r = try SubwooferAlignment.solve(mains: measured(delayMS: 2), sub: measured(delayMS: 2), options: opts)
        XCTAssertTrue(r.inverted)
        XCTAssertEqual(r.relativeDelayMS, 0, accuracy: 0.021)
        XCTAssertLessThan(r.lossDB, 0.01)
    }

    func testLevelMatchesTheMainsAroundTheCrossover() throws {
        let r = try SubwooferAlignment.solve(mains: measured(delayMS: 2, gainDB: -3), sub: measured(delayMS: 2, gainDB: 4))
        XCTAssertEqual(r.levelDB, -7, accuracy: 0.01)
        let loud = try SubwooferAlignment.solve(mains: measured(delayMS: 2, gainDB: 0), sub: measured(delayMS: 2, gainDB: -30))
        XCTAssertEqual(loud.levelDB, 10, "clamped to the sub range")
        XCTAssertTrue(loud.warnings.contains { $0.contains("gain knob") })
    }

    /// Real speakers: sealed-box mains rolling off at 60 Hz, a sub with an internal 120 Hz low-pass and a room mode.
    /// The pick must still beat both the naive zero delay and the wrong polarity clearly.
    func testRealisticSpeakersStillSumWell() throws {
        let mains = measured(delayMS: 3.2, filters: [PEQFilter(kind: .highPass, frequency: 60, gainDB: 0, q: 0.707)])
        let sub = measured(delayMS: 6.0, gainDB: 5, filters: [PEQFilter(kind: .lowPass, frequency: 120, gainDB: 0, q: 0.707),
                                                                PEQFilter(kind: .peaking, frequency: 45, gainDB: 6, q: 5)])
        let r = try SubwooferAlignment.solve(mains: mains, sub: sub)
        XCTAssertLessThan(r.lossDB, 0.5)
        XCTAssertLessThan(r.relativeDelayMS, 0, "the sub is farther: delay the mains")
        XCTAssertGreaterThan(r.otherPolarityLossDB, r.lossDB)
    }

    func testLevelAloneNeedsNoPhaseAndAgreesWithTheSolve() throws {
        let mains = measured(delayMS: 3), sub = measured(delayMS: 4, gainDB: -7.5)
        let magOnly = { (r: FrequencyResponse) in FrequencyResponse(frequencies: r.frequencies, magnitudeDB: r.magnitudeDB) }
        let l = SubwooferAlignment.matchedLevel(mains: magOnly(mains), sub: magOnly(sub))
        XCTAssertEqual(l.raw, 7.5, accuracy: 0.01)
        XCTAssertEqual(l.clamped, try SubwooferAlignment.solve(mains: mains, sub: sub).levelDB, accuracy: 1e-9)
        let far = SubwooferAlignment.matchedLevel(mains: magOnly(mains), sub: magOnly(measured(delayMS: 4, gainDB: -30)))
        XCTAssertEqual(far.raw, 30, accuracy: 0.01)
        XCTAssertEqual(far.clamped, 10, "clamped to the sub's level range")
    }

    func testRefusesWithoutPhaseOrOverlap() {
        let noPhase = FrequencyResponse(frequencies: grid, magnitudeDB: grid.map { _ in 0 })
        XCTAssertThrowsError(try SubwooferAlignment.solve(mains: noPhase, sub: measured(delayMS: 1))) {
            XCTAssertEqual($0 as? SubwooferAlignment.SolveError, .noPhase(which: "main speakers'"))
        }
        let narrow = measured(delayMS: 1).trimmed(to: 100...2_000)
        XCTAssertThrowsError(try SubwooferAlignment.solve(mains: measured(delayMS: 1), sub: narrow)) {
            guard case .noOverlap = $0 as? SubwooferAlignment.SolveError else { return XCTFail("\($0)") }
        }
    }

    func testDelayAtTheEdgeAndALargeLossWarn() throws {
        let far = try SubwooferAlignment.solve(mains: measured(delayMS: 1), sub: measured(delayMS: 11.5))
        XCTAssertTrue(far.warnings.contains { $0.contains("edge") }, "\(far.warnings)")
        // A deep notch in the sub right at the crossover can't be fixed by timing.
        let notched = measured(delayMS: 2, filters: [PEQFilter(kind: .peaking, frequency: 80, gainDB: -25, q: 1.5)])
        let mains = measured(delayMS: 2, filters: [PEQFilter(kind: .peaking, frequency: 90, gainDB: -25, q: 1.5)])
        let bad = try SubwooferAlignment.solve(mains: mains, sub: notched)
        XCTAssertGreaterThanOrEqual(bad.worstLossDB, bad.lossDB)
    }
}

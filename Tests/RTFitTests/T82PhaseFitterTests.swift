import RTCore
import XCTest
@testable import RTFit

/// Synthetic speakers with a known all-pass (excess phase) for the T82 phase fitter.
enum PhaseFixtures {
    static let fs = 48_000.0
    static let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 48)

    /// RBJ second-order all-pass.
    static func allPass(_ f0: Double, q: Double = 0.7071) -> Biquad {
        let w = 2 * Double.pi * f0 / fs, alpha = sin(w) / (2 * q), a0 = 1 + alpha
        return Biquad(b0: (1 - alpha) / a0, b1: -2 * cos(w) / a0, b2: (1 + alpha) / a0, a1: -2 * cos(w) / a0, a2: (1 - alpha) / a0)
    }

    /// Phase of the all-pass relative to high frequencies (where the fitter references the delay), degrees, unwrapped.
    static func allPassPhaseDeg(_ ap: Biquad, at f: Double) -> Double {
        var p = ap.response(at: f, sampleRate: fs).phase * 180 / .pi
        if p > 0 { p -= 360 }     // 0 … −360 from DC to Nyquist
        return p + 360            // relative to HF: +360 at DC … 0
    }

    /// One position: minimum-phase part (speaker roll-off + a position-specific peak) × optional all-pass × delay.
    static func position(allPass ap: Biquad?, extra: [PEQFilter] = [], delaySamples: Double = 0, invert: Bool = false,
                         roomPhaseDeg: ((Double) -> Double)? = nil) -> FrequencyResponse {
        let base: [PEQFilter] = [PEQFilter(kind: .highPass, frequency: 45, gainDB: 0, q: 0.54),
                                 PEQFilter(kind: .highPass, frequency: 45, gainDB: 0, q: 1.31)] + extra
        var mag = [Double](), ph = [Double]()
        for f in grid {
            var h = FilterCascade.complexResponse(filters: base, at: f, sampleRate: fs)
            if let ap { h = h * ap.response(at: f, sampleRate: fs) }
            var p: Double = h.phase * 180 / Double.pi
            p -= 360 * f * delaySamples / fs
            if invert { p += 180 }
            if let roomPhaseDeg { p += roomPhaseDeg(f) }
            mag.append(20 * log10(max(h.magnitude, 1e-12)))
            ph.append(FrequencyResponse.wrapPhase(p))
        }
        return FrequencyResponse(frequencies: grid, magnitudeDB: mag, phaseDeg: ph)
    }

    /// Three positions of the same speaker with different room peaks and small delay errors.
    static func positions(allPass ap: Biquad?) -> [PhasePosition] {
        let extras: [[PEQFilter]] = [
            [PEQFilter(kind: .peaking, frequency: 62, gainDB: 5, q: 6), PEQFilter(kind: .peaking, frequency: 180, gainDB: -4, q: 4)],
            [PEQFilter(kind: .peaking, frequency: 71, gainDB: -6, q: 5), PEQFilter(kind: .peaking, frequency: 240, gainDB: 3, q: 3)],
            [PEQFilter(kind: .peaking, frequency: 55, gainDB: 4, q: 4), PEQFilter(kind: .peaking, frequency: 130, gainDB: -3, q: 5)],
        ]
        return zip(extras, [0.0, 0.3, -0.2]).map { PhasePosition(response: position(allPass: ap, extra: $0.0, delaySamples: $0.1)) }
    }
}

final class T82PhaseFitterTests: XCTestCase {
    typealias F = PhaseFixtures

    func testMinimumPhaseOfAMinimumPhaseSystemLeavesNoExcess() throws {
        let r = F.position(allPass: nil, extra: [PEQFilter(kind: .peaking, frequency: 90, gainDB: 6, q: 4)], delaySamples: 0.4)
        let e = try XCTUnwrap(PhaseFitter.excessPhase(of: r))
        // The roll-off below the measured band is extrapolated, which leaves a few degrees near the bottom.
        let worstLow = zip(e.frequencies, e.phaseDeg).filter { $0.0 >= 30 && $0.0 < 60 }.map { abs($0.1) }.max() ?? 0
        let worst = zip(e.frequencies, e.phaseDeg).filter { $0.0 >= 60 && $0.0 <= 8000 }.map { abs($0.1) }.max() ?? 0
        XCTAssertLessThan(worstLow, 12)
        XCTAssertLessThan(worst, 6)
        XCTAssertEqual(e.delaySeconds * F.fs, 0.4, accuracy: 0.05)
        XCTAssertFalse(e.inverted)
    }

    func testExcessPhaseRecoversAnAllPass() throws {
        let ap = F.allPass(100)
        let e = try XCTUnwrap(PhaseFitter.excessPhase(of: F.position(allPass: ap, delaySamples: -0.3)))
        for (f, p) in zip(e.frequencies, e.phaseDeg) where f >= 30 && f <= 2000 {
            XCTAssertEqual(FrequencyResponse.wrapPhase(p - F.allPassPhaseDeg(ap, at: f)), 0, accuracy: 10, "at \(f) Hz")
        }
    }

    func testFitCorrectsACommonAllPass() throws {
        let ap = F.allPass(100)
        let fit = try PhaseFitter.fit(positions: F.positions(allPass: ap))
        XCTAssertNil(fit.right)
        XCTAssertLessThanOrEqual(fit.latencyMS, 20)
        XCTAssertLessThanOrEqual(fit.rippleDB, 0.3)
        XCTAssertGreaterThan(fit.left.maxCorrectionDeg, 150)
        XCTAssertEqual(fit.left.positions, 3)
        // Residual excess phase after the correction, relative to the top of the band: small across the band.
        let c = fit.left.curve
        let top = F.allPassPhaseDeg(ap, at: c.frequencies.last!)
        for (f, p) in zip(c.frequencies, c.phaseDeg) where f >= fit.left.bandMin * 1.2 {
            XCTAssertEqual(F.allPassPhaseDeg(ap, at: f) - top + p, 0, accuracy: 25, "residual at \(f) Hz")
        }
        XCTAssertEqual(c.phaseDeg.last!, 0)
        print("T82 fit: latency \(fit.latencyMS) ms, ripple \(fit.rippleDB) dB, phase error \(fit.phaseErrorDeg)°, band \(fit.left.bandMin)–\(fit.left.bandMax) Hz, max \(fit.left.maxCorrectionDeg)°, GD \(fit.left.maxGroupDelayMS) ms, coherence \(fit.left.meanCoherence)")
    }

    func testDeterministic() throws {
        let p = F.positions(allPass: F.allPass(120))
        XCTAssertEqual(try PhaseFitter.fit(positions: p), try PhaseFitter.fit(positions: p))
    }

    // MARK: Refusals

    func assertRefusal(_ body: @autoclosure () throws -> PhaseFit, _ check: (PhaseFitRefusal) -> Bool,
                       file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try body(), file: file, line: line) { e in
            guard let r = e as? PhaseFitRefusal else { return XCTFail("not a refusal: \(e)", file: file, line: line) }
            XCTAssertTrue(check(r), "unexpected refusal: \(r)", file: file, line: line)
            XCTAssertFalse(r.description.isEmpty, file: file, line: line)
        }
    }

    func testRefusesSinglePosition() {
        let p = F.positions(allPass: F.allPass(100))
        assertRefusal(try PhaseFitter.fit(positions: [p[0]])) { $0 == .tooFewPositions(found: 1, needed: 3) }
        assertRefusal(try PhaseFitter.fit(positions: Array(p.prefix(2)))) { $0 == .tooFewPositions(found: 2, needed: 3) }
    }

    func testRefusesMagnitudeOnlyData() {
        let p = F.positions(allPass: F.allPass(100)).map {
            PhasePosition(response: FrequencyResponse(frequencies: $0.response.frequencies, magnitudeDB: $0.response.magnitudeDB))
        }
        assertRefusal(try PhaseFitter.fit(positions: p)) { if case .noPhaseData = $0 { return true }; return false }
        assertRefusal(try PhaseFitter.fit(positions: [])) { if case .noPhaseData = $0 { return true }; return false }
    }

    func testRefusesFailedMeasurement() {
        var p = F.positions(allPass: F.allPass(100))
        p[1].failed = true
        assertRefusal(try PhaseFitter.fit(positions: p)) { $0 == .measurementFailed }
    }

    func testRefusesWhenNothingToCorrect() {
        assertRefusal(try PhaseFitter.fit(positions: F.positions(allPass: nil))) {
            if case .nothingToCorrect = $0 { return true }; return false
        }
    }

    func testRefusesWhenPositionsDisagree() {
        // Position-specific phase below 500 Hz (the room): each position rotates differently.
        let rooms: [(Double) -> Double] = [
            { f in f < 600 ? 140 * sin(log2(f / 20) * 2.1) : 0 },
            { f in f < 600 ? -150 * sin(log2(f / 20) * 1.3 + 1) : 0 },
            { f in f < 600 ? 160 * cos(log2(f / 20) * 2.9) : 0 },
        ]
        let p = rooms.map { PhasePosition(response: F.position(allPass: F.allPass(100), roomPhaseDeg: $0)) }
        assertRefusal(try PhaseFitter.fit(positions: p)) { if case .positionsDisagree = $0 { return true }; return false }
    }

    func testRefusesWithoutUsableBand() {
        let p = F.positions(allPass: F.allPass(100)).map { PhasePosition(response: $0.response, usableRange: 300...20_000) }
        assertRefusal(try PhaseFitter.fit(positions: p)) { if case .noUsableBand = $0 { return true }; return false }
    }

    func testRefusesBeyondTheLatencyCap() {
        // A 30 Hz all-pass needs far more than 4 ms of latency.
        var cfg = PhaseFitConfig()
        cfg.maxLatencyMS = 4
        assertRefusal(try PhaseFitter.fit(positions: F.positions(allPass: F.allPass(60, q: 1.5)), config: cfg)) {
            $0 == .latencyExceeded(capMS: 4)
        }
    }

    func testStereoNeedsBothChannels() throws {
        let good = F.positions(allPass: F.allPass(100))
        let fit = try PhaseFitter.fit(left: good, right: F.positions(allPass: F.allPass(140)))
        XCTAssertNotNil(fit.right)
        XCTAssertNotEqual(fit.left.curve, fit.right?.curve)
        assertRefusal(try PhaseFitter.fit(left: good, right: [good[0]])) {
            $0 == .channel("Right", .tooFewPositions(found: 1, needed: 3))
        }
    }

    /// Polarity and other constant per-position phase offsets are not the phase correction's business: the same
    /// positions with one inverted, and with a reflection-style half turn above 600 Hz at another, fit the same
    /// correction below it.
    func testConstantOffsetsDoNotChangeTheFit() throws {
        let ap = F.allPass(100)
        let e = try XCTUnwrap(PhaseFitter.excessPhase(of: F.position(allPass: ap, invert: true)))
        XCTAssertTrue(e.inverted)
        let clean = try PhaseFitter.fit(positions: F.positions(allPass: ap))
        var p = F.positions(allPass: ap)
        let r = p[0].response
        p[0] = PhasePosition(response: FrequencyResponse(frequencies: r.frequencies, magnitudeDB: r.magnitudeDB,
                                                         phaseDeg: r.phaseDeg!.map { FrequencyResponse.wrapPhase($0 + 180) }))
        let q = p[1].response
        let stepped = zip(q.frequencies, q.phaseDeg!).map { f, ph in
            FrequencyResponse.wrapPhase(ph - 360 * min(1, max(0, (f - 600) / 40)) * 0.5)   // a 180° step at 600–640 Hz
        }
        p[1] = PhasePosition(response: FrequencyResponse(frequencies: q.frequencies, magnitudeDB: q.magnitudeDB, phaseDeg: stepped))
        let fit = try PhaseFitter.fit(positions: p)
        XCTAssertEqual(fit.latencyMS, clean.latencyMS)
        for f in [30.0, 60, 100, 150, 250] {
            let a = PhaseFIR.phaseDeg(at: f, frequencies: fit.left.curve.frequencies, phaseDeg: fit.left.curve.phaseDeg)
            let b = PhaseFIR.phaseDeg(at: f, frequencies: clean.left.curve.frequencies, phaseDeg: clean.left.curve.phaseDeg)
            XCTAssertEqual(a, b, accuracy: 12, "at \(f) Hz")
        }
    }
}

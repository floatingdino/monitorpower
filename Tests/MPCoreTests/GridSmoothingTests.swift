import XCTest
@testable import MPCore

final class FrequencyGridTests: XCTestCase {
    func testLogSpacedPointsPerOctave() {
        let g = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_480, pointsPerOctave: 3)
        XCTAssertEqual(g.count, 31)
        XCTAssertEqual(g.first, 20)
        XCTAssertEqual(g.last, 20_480)
        for i in 1..<g.count { XCTAssertEqual(g[i] / g[i - 1], pow(2, 1.0 / 3), accuracy: 1e-9) }
    }

    func testLogSpacedNonIntegerSpanEndsAtFmax() {
        let g = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 12)
        XCTAssertEqual(g.first, 20)
        XCTAssertEqual(g.last, 20_000)
        XCTAssertTrue(zip(g, g.dropFirst()).allSatisfy { $0 < $1 })
    }

    func testLogSpacedCount() {
        let g = FrequencyGrid.logSpaced(fmin: 10, fmax: 10_000, count: 4)
        XCTAssertEqual(g[0], 10); XCTAssertEqual(g[1], 100, accuracy: 1e-9)
        XCTAssertEqual(g[2], 1000, accuracy: 1e-9); XCTAssertEqual(g[3], 10_000)
    }

    func testFFTBins() {
        let b = FrequencyGrid.fftBins(fftSize: 8, sampleRate: 800)
        XCTAssertEqual(b, [100, 200, 300, 400])
    }
}

final class InterpolationTests: XCTestCase {
    /// dB = 3 · log2(f / 100): linear in log-frequency, so interpolation must be exact.
    func slope(_ grid: [Double]) -> FrequencyResponse {
        FrequencyResponse(frequencies: grid, magnitudeDB: grid.map { 3 * log2($0 / 100) })
    }

    func testResampleIsExactForLogLinearCurve() {
        let src = slope(FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 3))
        let dst = FrequencyGrid.logSpaced(fmin: 25, fmax: 19_000, pointsPerOctave: 17)
        let r = src.resampled(to: dst, extrapolation: .none)!
        for (f, m) in zip(r.frequencies, r.magnitudeDB) { XCTAssertEqual(m, 3 * log2(f / 100), accuracy: 1e-9) }
        XCTAssertEqual(src.magnitude(at: 1000)!, 3 * log2(10), accuracy: 1e-9)
    }

    func testExtrapolationPolicies() {
        let src = slope([100, 200, 400])
        XCTAssertNil(src.resampled(to: [50, 100], extrapolation: .none))
        XCTAssertNil(src.magnitude(at: 800, extrapolation: .none))
        let hold = src.resampled(to: [50, 800], extrapolation: .hold)!
        XCTAssertEqual(hold.magnitudeDB, [0, 6])
        let lin = src.resampled(to: [50, 800], extrapolation: .linear)!
        XCTAssertEqual(lin.magnitudeDB[0], -3, accuracy: 1e-12)
        XCTAssertEqual(lin.magnitudeDB[1], 9, accuracy: 1e-12)
    }

    func testPhaseInterpolatesAcrossWrap() {
        let src = FrequencyResponse(frequencies: [100, 400], magnitudeDB: [0, 0], phaseDeg: [170, -170])
        let r = src.resampled(to: [200])!
        XCTAssertEqual(abs(r.phaseDeg![0]), 180, accuracy: 1e-9)
        XCTAssertEqual(FrequencyResponse.unwrapPhase([170, -170, -10, 170]), [170, 190, 350, 530])
        XCTAssertEqual(FrequencyResponse.wrapPhase(540), 180)
        XCTAssertEqual(FrequencyResponse.wrapPhase(-180), 180)
    }

    func testTrimmed() {
        let r = slope([50, 100, 200, 400]).trimmed(to: 100...300)
        XCTAssertEqual(r.frequencies, [100, 200])
    }
}

final class SmoothingTests: XCTestCase {
    func testFlatCurvePreservedOnNonUniformGrid() {
        // Mixed grid: linear FFT bins + a few irregular extra points.
        var grid = FrequencyGrid.fftBins(fftSize: 4096, sampleRate: 48_000)
        grid += [13, 17.5, 23.1]
        grid.sort()
        let flat = FrequencyResponse(frequencies: grid, magnitudeDB: grid.map { _ in -4.5 }, phaseDeg: grid.map { _ in 0 })
        for s in [Smoothing.fractionalOctave(1), .fractionalOctave(3), .fractionalOctave(48), .variable] {
            let r = flat.smoothed(s)
            XCTAssertNil(r.phaseDeg)
            for m in r.magnitudeDB { XCTAssertEqual(m, -4.5, accuracy: 1e-9) }
        }
        XCTAssertEqual(flat.smoothed(.none), flat)
    }

    func testCombIsReducedToPowerMean() {
        // |1 + a e^{-jωτ}|²: mean power over many periods is 1 + a².
        let a = 0.8, tau = 0.004  // 250 Hz comb spacing
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 384)
        let comb = FrequencyResponse(frequencies: grid, magnitudeDB: grid.map { f in
            let w = 2 * Double.pi * f * tau
            return 10 * log10(1 + a * a + 2 * a * cos(w))
        })
        func ripple(_ r: FrequencyResponse, above f0: Double) -> Double {
            let m = zip(r.frequencies, r.magnitudeDB).filter { $0.0 > f0 && $0.0 < 18_000 }.map(\.1)
            return m.max()! - m.min()!
        }
        let raw = ripple(comb, above: 8000)
        let s3 = comb.smoothed(octaveFraction: 3)
        let s1 = comb.smoothed(octaveFraction: 1)
        XCTAssertGreaterThan(raw, 15)
        XCTAssertLessThan(ripple(s3, above: 8000), 0.5)
        XCTAssertLessThan(ripple(s1, above: 8000), ripple(s3, above: 8000))
        let expected = 10 * log10(1 + a * a)
        for (f, m) in zip(s3.frequencies, s3.magnitudeDB) where f > 8000 && f < 18_000 {
            XCTAssertEqual(m, expected, accuracy: 0.25, "f=\(f)")
        }
        // Narrower smoothing keeps more ripple.
        XCTAssertGreaterThan(ripple(comb.smoothed(octaveFraction: 48), above: 8000), ripple(s3, above: 8000))
    }

    func testSmoothingIndependentOfGridDensity() {
        let fn: (Double) -> Double = { f in 6 * sin(log2(f) * 3) }  // smooth-ish wiggle
        let g1 = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 96)
        let g2 = FrequencyGrid.fftBins(fftSize: 65_536, sampleRate: 48_000).filter { $0 >= 20 && $0 <= 20_000 }
        let r1 = FrequencyResponse(frequencies: g1, magnitudeDB: g1.map(fn)).smoothed(octaveFraction: 6)
        let r2 = FrequencyResponse(frequencies: g2, magnitudeDB: g2.map(fn)).smoothed(octaveFraction: 6)
        let r2on1 = r2.resampled(to: g1.filter { $0 > 200 && $0 < 15_000 })!
        for (f, m) in zip(r2on1.frequencies, r2on1.magnitudeDB) {
            XCTAssertEqual(m, r1.magnitude(at: f)!, accuracy: 0.05, "f=\(f)")
        }
    }

    func testVariableBandwidth() {
        XCTAssertEqual(Smoothing.variable.bandwidthOctaves(at: 50), 1.0 / 48, accuracy: 1e-12)
        XCTAssertEqual(Smoothing.variable.bandwidthOctaves(at: 20_000), 1.0 / 3, accuracy: 1e-12)
        let mid = Smoothing.variable.bandwidthOctaves(at: 1000)
        XCTAssertGreaterThan(mid, 1.0 / 48); XCTAssertLessThan(mid, 1.0 / 3)
        XCTAssertEqual(Smoothing.fractionalOctave(6).bandwidthOctaves(at: 123), 1.0 / 6)
    }
}

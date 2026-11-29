import XCTest
@testable import MPCore

final class ResponseMathTests: XCTestCase {
    let g = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 24)

    func flat(_ dB: Double, _ grid: [Double]? = nil) -> FrequencyResponse {
        let gr = grid ?? g
        return FrequencyResponse(frequencies: gr, magnitudeDB: gr.map { _ in dB })
    }

    func testOffsetAndOperators() {
        let a = flat(1)
        XCTAssertEqual(a.offset(by: 2).magnitudeDB.first, 3)
        XCTAssertEqual((a + 2).magnitudeDB.last, 3)
        XCTAssertEqual((a - 2).magnitudeDB.last, -1)
    }

    func testAddSubtractAlignsGrids() {
        let a = FrequencyResponse(frequencies: g, magnitudeDB: g.map { 2 * log2($0 / 1000) })
        let otherGrid = FrequencyGrid.logSpaced(fmin: 10, fmax: 30_000, pointsPerOctave: 5)
        let b = FrequencyResponse(frequencies: otherGrid, magnitudeDB: otherGrid.map { -log2($0 / 1000) })
        let sum = a + b
        XCTAssertEqual(sum.frequencies, g)
        for (f, m) in zip(sum.frequencies, sum.magnitudeDB) { XCTAssertEqual(m, log2(f / 1000), accuracy: 1e-9) }
        let diff = a - b
        for (f, m) in zip(diff.frequencies, diff.magnitudeDB) { XCTAssertEqual(m, 3 * log2(f / 1000), accuracy: 1e-9) }
        // Out-of-range with .none fails; with .hold succeeds.
        let narrow = flat(0, [100, 1000])
        XCTAssertNil(a.adding(narrow, extrapolation: .none))
        XCTAssertNotNil(a.adding(narrow, extrapolation: .hold))
    }

    func testPhaseCombination() {
        let a = FrequencyResponse(frequencies: [100, 200], magnitudeDB: [0, 0], phaseDeg: [100, 10])
        let b = FrequencyResponse(frequencies: [100, 200], magnitudeDB: [1, 1], phaseDeg: [100, 20])
        XCTAssertEqual((a + b).phaseDeg!, [-160, 30])
        XCTAssertEqual((a - b).phaseDeg!, [0, -10])
        XCTAssertNil((a + flat(0, [100, 200])).phaseDeg)
    }

    func testCascadeAdditionMatchesFilterCascade() {
        let fs = 48_000.0
        let f1 = PEQFilter(kind: .peaking, frequency: 500, gainDB: 4, q: 2)
        let f2 = PEQFilter(kind: .highShelf, frequency: 4000, gainDB: -3, q: 0.7)
        let sum = f1.response(on: g, sampleRate: fs) + f2.response(on: g, sampleRate: fs)
        let c = FilterCascade.response(filters: [f1, f2], frequencies: g, sampleRate: fs)
        for i in g.indices {
            XCTAssertEqual(sum.magnitudeDB[i], c.magnitudeDB[i], accuracy: 1e-9)
            XCTAssertEqual(FrequencyResponse.wrapPhase(sum.phaseDeg![i] - c.phaseDeg![i]), 0, accuracy: 1e-6)
        }
    }

    func testMeanLevelIsLogFrequencyWeighted() {
        // dB = 6·log2(f/200) over 200…800 Hz: mean over log-f is 6 (midpoint of 0…12).
        let grid = [200.0, 210, 220, 230, 240, 800]  // deliberately lopsided sampling
        let r = FrequencyResponse(frequencies: grid, magnitudeDB: grid.map { 6 * log2($0 / 200) })
        XCTAssertEqual(r.meanLevel(in: 200...800)!, 6, accuracy: 1e-9)
        XCTAssertNil(r.meanLevel(in: 1000...2000))
        // Power mean of 0 dB and 10 dB halves.
        let p = FrequencyResponse(frequencies: [100, 1000, 1001, 10_000], magnitudeDB: [0, 0, 10, 10])
        XCTAssertEqual(p.meanPowerLevel(in: 100...10_000)!, 10 * log10(5.5), accuracy: 0.01)
    }

    func testNormalizeToReferenceBand() {
        let r = FrequencyResponse(frequencies: g, magnitudeDB: g.map { 80 + 3 * sin(log2($0)) })
        let n = r.normalized()
        XCTAssertEqual(n.meanLevel(in: 200...2000)!, 0, accuracy: 1e-9)
        let n2 = r.normalized(to: 1000...4000, level: 75)
        XCTAssertEqual(n2.meanLevel(in: 1000...4000)!, 75, accuracy: 1e-9)
        // Shape preserved.
        XCTAssertEqual(n.magnitudeDB[5] - n.magnitudeDB[50], r.magnitudeDB[5] - r.magnitudeDB[50], accuracy: 1e-9)
    }

    func testPowerAndDBAverage() {
        let a = flat(0), b = flat(10, FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 7))
        let pa = FrequencyResponse.powerAverage([a, b])!
        let da = FrequencyResponse.dbAverage([a, b])!
        XCTAssertEqual(pa.frequencies, g)
        for m in pa.magnitudeDB { XCTAssertEqual(m, 10 * log10(5.5), accuracy: 1e-9) }
        for m in da.magnitudeDB { XCTAssertEqual(m, 5, accuracy: 1e-9) }
        XCTAssertNil(FrequencyResponse.powerAverage([]))
        let onGrid = FrequencyResponse.dbAverage([a, b], grid: [100, 1000])!
        XCTAssertEqual(onGrid.frequencies, [100, 1000])
        // Averaging identical curves is identity.
        let wig = FrequencyResponse(frequencies: g, magnitudeDB: g.map { sin($0) })
        let same = FrequencyResponse.powerAverage([wig, wig, wig])!
        for i in g.indices { XCTAssertEqual(same.magnitudeDB[i], wig.magnitudeDB[i], accuracy: 1e-9) }
    }

    func testDeviation() {
        let ref = FrequencyResponse(frequencies: g, magnitudeDB: g.map { sin(log2($0)) })
        let off = ref.offset(by: 1.5)
        let d = off.deviation(from: ref, in: 100...10_000)!
        XCTAssertEqual(d.rms, 1.5, accuracy: 1e-9)
        XCTAssertEqual(d.maxAbs, 1.5, accuracy: 1e-9)
        XCTAssertEqual(d.mean, 1.5, accuracy: 1e-9)

        // A single +3 dB spike at one vertex is found exactly; RMS is small.
        var spiked = ref
        let k = g.firstIndex { $0 > 1000 }!
        spiked.magnitudeDB[k] += 3
        let ds = spiked.deviation(from: ref, in: 100...10_000)!
        XCTAssertEqual(ds.maxAbs, 3, accuracy: 1e-9)
        XCTAssertEqual(ds.maxAbsFrequency, g[k], accuracy: 1e-9)
        XCTAssertLessThan(ds.rms, 0.5)
        XCTAssertGreaterThan(ds.rms, 0)

        // Out-of-band differences are ignored; no overlap → nil.
        var outside = ref
        outside.magnitudeDB[0] += 20
        XCTAssertEqual(outside.deviation(from: ref, in: 100...10_000)!.maxAbs, 0, accuracy: 1e-12)
        XCTAssertNil(ref.deviation(from: flat(0, [30_000, 40_000]), in: 100...10_000))

        // Square-wave ±1 dB deviation in log-f → RMS 1, mean 0.
        let sq = FrequencyResponse(frequencies: [100, 999.999, 1000, 10_000], magnitudeDB: [1, 1, -1, -1])
        let dq = sq.deviation(from: flat(0, [100, 10_000]), in: 100...10_000)!
        XCTAssertEqual(dq.rms, 1, accuracy: 1e-3)
        XCTAssertEqual(dq.mean, 0, accuracy: 1e-3)
    }
}

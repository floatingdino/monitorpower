import Foundation
import MPCore
import XCTest
@testable import MPFit

final class MinimumPhaseFIRTests: XCTestCase {
    let checkFreqs = FrequencyGrid.logSpaced(fmin: 50, fmax: 16_000, pointsPerOctave: 6)

    func testMagnitudeMatchesRequestedCurve() {
        let filters = [PEQFilter(kind: .lowShelf, frequency: 120, gainDB: 5, q: 0.7),
                       pk(1000, -6, 1.5), pk(4000, 4, 2), PEQFilter(kind: .highShelf, frequency: 9000, gainDB: -4, q: 0.7)]
        let grid = FrequencyGrid.logSpaced(fmin: 5, fmax: 24_000, pointsPerOctave: 48)
        let curve = FilterCascade.response(filters: filters, frequencies: grid, sampleRate: fs)
        let taps = MinimumPhaseFIR.design(magnitude: curve, taps: 4096, sampleRate: fs)
        XCTAssertEqual(taps.count, 4096)
        let got = MinimumPhaseFIR.magnitudeDB(taps: taps, at: checkFreqs, sampleRate: fs)
        let want = checkFreqs.map { curve.magnitude(at: $0)! }
        let maxErr = zip(got, want).map { abs($0 - $1) }.max()!
        print("[T07] FIR (4096 taps) max magnitude error 50 Hz–16 kHz: \(String(format: "%.3f", maxErr)) dB")
        XCTAssertLessThan(maxErr, 0.5)

        // Minimum phase: energy is front-loaded.
        let e = taps.map { Double($0 * $0) }
        let total = e.reduce(0, +)
        XCTAssertGreaterThan(e.prefix(256).reduce(0, +) / total, 0.95)
    }

    func testDesignFromFiltersMatchesCascade() {
        let filters = [pk(80, -8, 4), pk(2500, 3, 1)]
        let taps = MinimumPhaseFIR.design(filters: filters, preampDB: -3.5, taps: 8192, sampleRate: fs)
        let got = MinimumPhaseFIR.magnitudeDB(taps: taps, at: checkFreqs, sampleRate: fs)
        let want = FilterCascade.response(filters: filters, preampDB: -3.5, frequencies: checkFreqs, sampleRate: fs).magnitudeDB
        let maxErr = zip(got, want).map { abs($0 - $1) }.max()!
        XCTAssertLessThan(maxErr, 0.5)
    }
}

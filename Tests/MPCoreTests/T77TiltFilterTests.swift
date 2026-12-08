import Foundation
import XCTest
@testable import MPCore

/// T77: the tilt filter's biquad against the RBJ shelf maths it is defined by.
final class T77TiltFilterTests: XCTestCase {
    let fs = 48_000.0
    let grid = FrequencyGrid.logSpaced(fmin: 5, fmax: 23_000, pointsPerOctave: 12)

    func tilt(_ g: Double, _ f: Double = 1_000, q: Double = 0.4) -> PEQFilter {
        PEQFilter(kind: .tilt, frequency: f, gainDB: g, q: q)
    }

    /// Tilt = RBJ high shelf of the same gain/frequency/Q with a broadband −gain/2, coefficient for coefficient.
    func testCoefficientsAreTheHighShelfMinusHalfTheGain() {
        for g in [-9.0, -3, 0.5, 6] {
            for q in [0.3, 0.5, 0.707] {
                let t = Biquad(filter: tilt(g, 700, q: q), sampleRate: fs)
                let hs = Biquad(filter: PEQFilter(kind: .highShelf, frequency: 700, gainDB: g, q: q), sampleRate: fs)
                let k = pow(10, -g / 40)
                XCTAssertEqual(t.b0, hs.b0 * k, accuracy: 1e-12); XCTAssertEqual(t.b1, hs.b1 * k, accuracy: 1e-12)
                XCTAssertEqual(t.b2, hs.b2 * k, accuracy: 1e-12)
                XCTAssertEqual(t.a1, hs.a1, accuracy: 1e-15); XCTAssertEqual(t.a2, hs.a2, accuracy: 1e-15)
            }
        }
    }

    /// The response is the high shelf's −gain/2 and, equally, the low shelf of −gain +gain/2 (one biquad both ways).
    func testResponseMatchesBothShelfForms() {
        for g in [-8.0, 4] {
            let t = tilt(g).response(on: grid, sampleRate: fs)
            let hs = PEQFilter(kind: .highShelf, frequency: 1_000, gainDB: g, q: 0.4).response(on: grid, sampleRate: fs)
            let ls = PEQFilter(kind: .lowShelf, frequency: 1_000, gainDB: -g, q: 0.4).response(on: grid, sampleRate: fs)
            for i in grid.indices {
                XCTAssertEqual(t.magnitudeDB[i], hs.magnitudeDB[i] - g / 2, accuracy: 1e-9)
                XCTAssertEqual(t.magnitudeDB[i], ls.magnitudeDB[i] + g / 2, accuracy: 1e-9)
                XCTAssertEqual(t.phaseDeg![i], hs.phaseDeg![i], accuracy: 1e-9, "a positive scale keeps the phase")
            }
        }
    }

    /// 0 dB at the pivot, ±gain/2 at the ends, monotonic in between for Q ≤ 1/√2.
    func testShapePivotsOnZero() {
        let f = tilt(6, 1_000, q: 0.5)
        let b = f.biquad(sampleRate: fs)
        XCTAssertEqual(b.magnitudeDB(at: 1_000, sampleRate: fs), 0, accuracy: 1e-9)
        XCTAssertEqual(b.magnitudeDB(at: 2, sampleRate: fs), -3, accuracy: 0.01)
        XCTAssertEqual(b.magnitudeDB(at: 23_900, sampleRate: fs), 3, accuracy: 0.05)
        let m = f.response(on: grid, sampleRate: fs).magnitudeDB
        for i in 1..<m.count { XCTAssertGreaterThanOrEqual(m[i], m[i - 1] - 1e-12) }
        XCTAssertEqual(Biquad(filter: tilt(0), sampleRate: fs).magnitudeDB(at: 5_000, sampleRate: fs), 0, accuracy: 1e-12)
        var off = tilt(6); off.enabled = false
        XCTAssertEqual(off.biquad(sampleRate: fs), .identity)
    }

    /// The realtime processor (the engine's arithmetic) plays the response the maths predicts.
    func testProcessorMatchesResponse() {
        let f = tilt(-6, 2_000)
        for freq in [50.0, 2_000, 12_000] {
            let p = BiquadProcessor(channelCount: 1, filters: [f], preampDB: 0, sampleRate: fs)
            let n = 48_000
            var buf = [(0..<n).map { Float(sin(2 * Double.pi * freq * Double($0) / fs)) }]
            p.process(&buf)
            let tail = buf[0][(n / 2)...].map { Double($0) }
            let rms = (tail.reduce(0) { $0 + $1 * $1 } / Double(tail.count)).squareRoot()
            XCTAssertEqual(20 * log10(rms * 2.0.squareRoot()), f.biquad(sampleRate: fs).magnitudeDB(at: freq, sampleRate: fs),
                           accuracy: 0.01, "\(freq) Hz")
        }
    }

    /// `tiltAsShelf`: shelf + broadband offset has the tilt's exact response; the shelf is always a boost.
    func testShelfDecomposition() throws {
        for g in [-7.5, 5] {
            let t = tilt(g, 1_500, q: 0.45)
            let d = try XCTUnwrap(t.tiltAsShelf)
            XCTAssertEqual(d.shelf.kind, g > 0 ? .highShelf : .lowShelf)
            XCTAssertEqual(d.shelf.gainDB, abs(g)); XCTAssertEqual(d.shelf.q, 0.45); XCTAssertEqual(d.shelf.frequency, 1_500)
            XCTAssertEqual(d.gainOffsetDB, -abs(g) / 2)
            let a = t.response(on: grid, sampleRate: fs).magnitudeDB
            let b = FilterCascade.response(filters: [d.shelf], preampDB: d.gainOffsetDB, frequencies: grid, sampleRate: fs).magnitudeDB
            for i in grid.indices { XCTAssertEqual(a[i], b[i], accuracy: 1e-9) }
        }
        var off = tilt(4); off.enabled = false
        XCTAssertEqual(off.tiltAsShelf?.gainOffsetDB, 0)
        XCTAssertEqual(off.tiltAsShelf?.shelf.enabled, false)
        XCTAssertNil(PEQFilter(kind: .highShelf, frequency: 1_000, gainDB: 3, q: 0.7).tiltAsShelf)
    }

    func testCodableRawValue() throws {
        let data = try JSONEncoder().encode(tilt(3))
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("\"tilt\""))
        XCTAssertEqual(try JSONDecoder().decode(PEQFilter.self, from: data), tilt(3))
    }
}

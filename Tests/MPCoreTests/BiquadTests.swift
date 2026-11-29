import XCTest
@testable import MPCore

final class BiquadTests: XCTestCase {
    let rates: [Double] = [44_100, 48_000, 96_000]

    func testPeakingGainAtCentreEqualsGain() {
        for fs in rates {
            for g in [-12.0, -3, 0.5, 6, 15] {
                for q in [0.3, 1, 4.3, 10] {
                    for fc in [30.0, 1000, 12_000] {
                        let b = PEQFilter(kind: .peaking, frequency: fc, gainDB: g, q: q).biquad(sampleRate: fs)
                        XCTAssertEqual(b.magnitudeDB(at: fc, sampleRate: fs), g, accuracy: 1e-9)
                        XCTAssertEqual(b.phaseDeg(at: fc, sampleRate: fs), 0, accuracy: 1e-6)
                        // DC and Nyquist are unity for a peaking filter.
                        XCTAssertEqual(b.magnitudeDB(at: 0, sampleRate: fs), 0, accuracy: 1e-9)
                        XCTAssertEqual(b.magnitudeDB(at: fs / 2, sampleRate: fs), 0, accuracy: 1e-6)
                    }
                }
            }
        }
    }

    func testPeakingBandEdgesFollowRBJBandwidth() {
        // Analog prototype is symmetric in log-frequency; at low fc bilinear warping is negligible.
        let fs = 48_000.0, fc = 100.0
        let b = PEQFilter(kind: .peaking, frequency: fc, gainDB: 6, q: 2).biquad(sampleRate: fs)
        for r in [1.1, 1.5, 2.0] {
            XCTAssertEqual(b.magnitudeDB(at: fc * r, sampleRate: fs), b.magnitudeDB(at: fc / r, sampleRate: fs),
                           accuracy: 0.01)
        }
    }

    func testShelves() {
        for fs in rates {
            for g in [-9.0, 4, 12] {
                for q in [0.5, 0.7071, 1.2] {
                    let fc = 300.0
                    let ls = PEQFilter(kind: .lowShelf, frequency: fc, gainDB: g, q: q).biquad(sampleRate: fs)
                    XCTAssertEqual(ls.magnitudeDB(at: 0, sampleRate: fs), g, accuracy: 1e-9)
                    XCTAssertEqual(ls.magnitudeDB(at: fs / 2, sampleRate: fs), 0, accuracy: 1e-6)
                    XCTAssertEqual(ls.magnitudeDB(at: fc, sampleRate: fs), g / 2, accuracy: 1e-9)
                    let hs = PEQFilter(kind: .highShelf, frequency: fc * 10, gainDB: g, q: q).biquad(sampleRate: fs)
                    XCTAssertEqual(hs.magnitudeDB(at: 0, sampleRate: fs), 0, accuracy: 1e-9)
                    XCTAssertEqual(hs.magnitudeDB(at: fs / 2, sampleRate: fs), g, accuracy: 1e-6)
                    XCTAssertEqual(hs.magnitudeDB(at: fc * 10, sampleRate: fs), g / 2, accuracy: 1e-9)
                }
            }
        }
    }

    func testShelfQChangesSlope() {
        let fs = 48_000.0
        let lo = PEQFilter(kind: .lowShelf, frequency: 200, gainDB: 10, q: 0.5).biquad(sampleRate: fs)
        let hi = PEQFilter(kind: .lowShelf, frequency: 200, gainDB: 10, q: 1.5).biquad(sampleRate: fs)
        // Higher Q is steeper: closer to full gain just below fc (and overshoots).
        XCTAssertGreaterThan(hi.magnitudeDB(at: 120, sampleRate: fs), lo.magnitudeDB(at: 120, sampleRate: fs))
    }

    func testLowAndHighPass() {
        for fs in rates {
            for q in [0.5, 0.7071067811865476, 2] {
                let fc = 1000.0
                let lp = PEQFilter(kind: .lowPass, frequency: fc, gainDB: 99, q: q).biquad(sampleRate: fs)
                XCTAssertEqual(lp.magnitudeDB(at: 0, sampleRate: fs), 0, accuracy: 1e-9)
                XCTAssertEqual(lp.magnitudeDB(at: fc, sampleRate: fs), 20 * log10(q), accuracy: 1e-9)
                XCTAssertEqual(lp.phaseDeg(at: fc, sampleRate: fs), -90, accuracy: 1e-6)
                XCTAssertLessThan(lp.magnitudeDB(at: fs / 2 * 0.999, sampleRate: fs), -80)
                let hp = PEQFilter(kind: .highPass, frequency: fc, gainDB: 99, q: q).biquad(sampleRate: fs)
                XCTAssertEqual(hp.magnitudeDB(at: fs / 2, sampleRate: fs), 0, accuracy: 1e-6)
                XCTAssertEqual(hp.magnitudeDB(at: fc, sampleRate: fs), 20 * log10(q), accuracy: 1e-9)
                XCTAssertEqual(hp.phaseDeg(at: fc, sampleRate: fs), 90, accuracy: 1e-6)
                XCTAssertLessThan(hp.magnitudeDB(at: 1, sampleRate: fs), -110)
            }
        }
        // Butterworth LPF: -12 dB/oct well above fc (but well below Nyquist).
        let lp = PEQFilter(kind: .lowPass, frequency: 100, gainDB: 0, q: 0.7071).biquad(sampleRate: 96_000)
        let slope = lp.magnitudeDB(at: 1600, sampleRate: 96_000) - lp.magnitudeDB(at: 800, sampleRate: 96_000)
        XCTAssertEqual(slope, -12, accuracy: 0.1)
    }

    func testDisabledIsIdentity() {
        let f = PEQFilter(kind: .peaking, frequency: 1000, gainDB: 6, q: 1, enabled: false)
        XCTAssertEqual(f.biquad(sampleRate: 48_000), .identity)
        let r = FilterCascade.response(filters: [f], preampDB: 0, frequencies: [100, 1000], sampleRate: 48_000)
        XCTAssertEqual(r.magnitudeDB, [0, 0])
    }

    func testCascadeIsSumOfSectionsPlusPreamp() {
        let fs = 48_000.0
        let filters = [
            PEQFilter(kind: .lowShelf, frequency: 105, gainDB: 5, q: 0.7),
            PEQFilter(kind: .peaking, frequency: 1200, gainDB: -4, q: 3),
            PEQFilter(kind: .highPass, frequency: 25, gainDB: 0, q: 0.7071),
            PEQFilter(kind: .peaking, frequency: 5000, gainDB: 9, q: 1, enabled: false),
        ]
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 12)
        let cascade = FilterCascade.response(filters: filters, preampDB: -6, frequencies: grid, sampleRate: fs)
        let singles = filters.filter(\.enabled).map { $0.response(on: grid, sampleRate: fs) }
        for i in grid.indices {
            let sumMag = singles.reduce(-6.0) { $0 + $1.magnitudeDB[i] }
            let sumPh = singles.reduce(0.0) { $0 + $1.phaseDeg![i] }
            XCTAssertEqual(cascade.magnitudeDB[i], sumMag, accuracy: 1e-9)
            XCTAssertEqual(FrequencyResponse.wrapPhase(cascade.phaseDeg![i] - sumPh), 0, accuracy: 1e-6)
            let c = FilterCascade.complexResponse(filters: filters, preampDB: -6, at: grid[i], sampleRate: fs)
            XCTAssertEqual(20 * log10(c.magnitude), cascade.magnitudeDB[i], accuracy: 1e-9)
        }
    }

    func testFrequencyClampedBelowNyquist() {
        let b = PEQFilter(kind: .lowPass, frequency: 30_000, gainDB: 0, q: 0.7).biquad(sampleRate: 48_000)
        XCTAssertTrue([b.b0, b.b1, b.b2, b.a1, b.a2].allSatisfy(\.isFinite))
    }
}

final class BiquadProcessorTests: XCTestCase {
    let fs = 48_000.0
    let filters = [
        PEQFilter(kind: .lowShelf, frequency: 80, gainDB: 6, q: 0.7071),
        PEQFilter(kind: .peaking, frequency: 1000, gainDB: -8, q: 4),
        PEQFilter(kind: .highShelf, frequency: 8000, gainDB: 3, q: 0.9),
        PEQFilter(kind: .highPass, frequency: 20, gainDB: 0, q: 0.7071),
        PEQFilter(kind: .lowPass, frequency: 18_000, gainDB: 0, q: 0.7071),
    ]

    func testImpulseResponseFFTMatchesAnalyticResponse() {
        let n = 1 << 16  // long enough for the 20 Hz HPF to decay below Float precision
        let p = BiquadProcessor(channelCount: 1, filters: filters, preampDB: -2, sampleRate: fs)
        var x = [[Float](repeating: 0, count: n)]
        x[0][0] = 1
        p.process(&x)
        let spec = FFT.forward(real: x[0].map(Double.init))
        var checked = 0
        for k in stride(from: 1, to: n / 2, by: 37) {
            let f = Double(k) * fs / Double(n)
            let h = FilterCascade.complexResponse(filters: filters, preampDB: -2, at: f, sampleRate: fs)
            let mag = 20 * log10(h.magnitude)
            guard mag > -60 else { continue }
            let m = (spec.real[k] * spec.real[k] + spec.imag[k] * spec.imag[k]).squareRoot()
            XCTAssertEqual(20 * log10(m), mag, accuracy: 0.01, "f=\(f)")
            let ph = atan2(spec.imag[k], spec.real[k]) * 180 / .pi
            XCTAssertEqual(FrequencyResponse.wrapPhase(ph - h.phase * 180 / .pi), 0, accuracy: 0.2, "f=\(f)")
            checked += 1
        }
        XCTAssertGreaterThan(checked, 400)
    }

    func testSteadyStateSineGainAtPeakingCentre() {
        let p = BiquadProcessor(channelCount: 1, filters: [PEQFilter(kind: .peaking, frequency: 1000, gainDB: 9, q: 2)],
                                sampleRate: fs)
        let n = 48_000
        var x = [(0..<n).map { Float(0.1 * sin(2 * Double.pi * 1000 * Double($0) / fs)) }]
        p.process(&x)
        let tail = x[0][(n - 4800)...]
        let rms = (tail.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(tail.count)).squareRoot()
        XCTAssertEqual(20 * log10(rms / (0.1 / 2.0.squareRoot())), 9, accuracy: 0.01)
    }

    func testInterleavedPlanarAndArrayAgree() {
        let frames = 4096, chans = 3
        let input: [[Float]] = (0..<chans).map { c in
            (0..<frames).map { Float(sin(Double($0) * 0.013 * Double(c + 1)) * 0.5) }
        }
        // Array path
        var arr = input
        BiquadProcessor(channelCount: chans, filters: filters, preampDB: 1, sampleRate: fs).process(&arr)
        // Interleaved path, processed in odd-sized blocks to exercise state carry-over.
        var inter = [Float](repeating: 0, count: frames * chans)
        for f in 0..<frames { for c in 0..<chans { inter[f * chans + c] = input[c][f] } }
        let pi = BiquadProcessor(channelCount: chans, filters: filters, preampDB: 1, sampleRate: fs)
        inter.withUnsafeMutableBufferPointer { bp in
            var start = 0
            while start < frames {
                let len = min(333, frames - start)
                pi.process(interleaved: bp.baseAddress! + start * chans, frameCount: len)
                start += len
            }
        }
        // Planar path
        var (c0, c1, c2) = (input[0], input[1], input[2])
        let pp = BiquadProcessor(channelCount: chans, filters: filters, preampDB: 1, sampleRate: fs)
        c0.withUnsafeMutableBufferPointer { b0 in
            c1.withUnsafeMutableBufferPointer { b1 in
                c2.withUnsafeMutableBufferPointer { b2 in
                    let ptrs = [b0.baseAddress!, b1.baseAddress!, b2.baseAddress!]
                    ptrs.withUnsafeBufferPointer { pp.process(planar: $0.baseAddress!, channelCount: 3, frameCount: frames) }
                }
            }
        }
        let planar = [c0, c1, c2]
        for c in 0..<chans {
            for f in 0..<frames {
                XCTAssertEqual(arr[c][f], inter[f * chans + c])
                XCTAssertEqual(arr[c][f], planar[c][f])
            }
        }
    }

    func testChannelsHaveIndependentState() {
        let p = BiquadProcessor(channelCount: 2, filters: filters, sampleRate: fs)
        var x: [[Float]] = [[1] + [Float](repeating: 0, count: 511), [Float](repeating: 0, count: 512)]
        p.process(&x)
        XCTAssertTrue(x[1].allSatisfy { $0 == 0 })
        XCTAssertTrue(x[0].contains { $0 != 0 })
    }

    func testUpdateAndReset() {
        let p = BiquadProcessor(channelCount: 1, maxSections: 4)
        var x: [[Float]] = [[0.25, -0.5, 1]]
        p.process(&x)  // no sections: passthrough
        XCTAssertEqual(x[0], [0.25, -0.5, 1])
        p.update(sections: [], preampGain: 2)
        p.process(&x)
        XCTAssertEqual(x[0], [0.5, -1, 2])

        p.update(filters: [filters[1]], preampDB: 0, sampleRate: fs)
        var imp1: [[Float]] = [[1] + [Float](repeating: 0, count: 63)]
        p.process(&imp1)
        var imp2: [[Float]] = [[1] + [Float](repeating: 0, count: 63)]
        p.process(&imp2)  // state carried over: differs from fresh impulse response
        XCTAssertNotEqual(imp1[0], imp2[0])
        p.reset()
        var imp3: [[Float]] = [[1] + [Float](repeating: 0, count: 63)]
        p.process(&imp3)
        XCTAssertEqual(imp1[0], imp3[0])
        XCTAssertEqual(p.sectionCount, 1)
    }
}

import MPCore
import XCTest
@testable import MPMeasure

/// T38: periodic pink noise and the moving-mic (RTA-average) estimator on synthetic systems.
final class T38MovingMicTests: XCTestCase {
    let fs = 48_000.0

    func filtered(_ x: [Float], _ filters: [PEQFilter], gainDB: Double = 0, delay: Int = 100) -> [Float] {
        var b = [x]
        BiquadProcessor(channelCount: 1, filters: filters, preampDB: gainDB, sampleRate: fs).process(&b)
        return [Float](repeating: 0, count: delay) + b[0].prefix(x.count - delay)
    }

    func gaussian(_ n: Int, dBFS: Double, seed: UInt64) -> [Float] {
        var s = seed
        func u() -> Double { s = s &* 6364136223846793005 &+ 1442695040888963407; return (Double(s >> 11) + 0.5) / Double(1 << 53) }
        let a = pow(10, dBFS / 20) / 2.0.squareRoot()
        return (0..<n).map { _ in Float(a * (-2 * log(u())).squareRoot() * cos(2 * .pi * u())) }
    }

    func testEstimatesAKnownFilterExactly() throws {
        let noise = PeriodicPinkNoise(sampleRate: fs, levelDBFS: -20)
        let filters = [PEQFilter(kind: .peaking, frequency: 80, gainDB: 8, q: 4), PEQFilter(kind: .highShelf, frequency: 5000, gainDB: -4, q: 0.7)]
        var a = MovingMicAverager(noise: noise)
        let n = Int(1.25 * fs)
        for s in 0..<4 { a.addSegment(mic: filtered(noise.samples(count: n, startingAt: s * n), filters, gainDB: -6)) }
        let r = try a.result()
        let truth = r.response.frequencies.map { f in
            -6 + filters.reduce(0.0) { $0 + 20 * log10(Biquad(filter: $1, sampleRate: fs).response(at: f, sampleRate: fs).magnitude) }
        }
        // 1/12-octave band averages of a smooth response: within 0.25 dB above 100 Hz; the Q4 peak at 80 Hz is
        // averaged over ≥ 3 bins (4.4 Hz), so it reads a little low.
        for (i, f) in r.response.frequencies.enumerated() where f >= 100 && f <= 20_000 {
            XCTAssertEqual(r.response.magnitudeDB[i], truth[i], accuracy: 0.25, "at \(f) Hz")
        }
        let i80 = r.response.frequencies.firstIndex { $0 >= 80 }!
        XCTAssertEqual(r.response.magnitudeDB[i80], truth[i80], accuracy: 0.6)
        XCTAssertNil(r.response.phaseDeg)
        XCTAssertFalse(MovingMicResult.providesImpulseResponse)
        XCTAssertEqual(r.frameCount, 8)
        XCTAssertEqual(r.quality.issues.first?.code, .noNoiseEstimate, "no pre-roll: SNR unknown, warned")
        XCTAssertEqual(r.quality.verdict, .warn)
        XCTAssertNotNil(r.quality.usableRange)
    }

    func testLoopbackReferenceRemovesTheOutputGain() throws {
        let noise = PeriodicPinkNoise(sampleRate: fs, levelDBFS: -20)
        var gen = MovingMicAverager(noise: noise), loop = MovingMicAverager(noise: noise)
        let n = Int(1.25 * fs)
        for s in 0..<3 {
            // The output was turned down 5 dB after the generator (e.g. a ceiling guard): the mic hears −5 dB.
            let played = noise.samples(count: n, startingAt: s * n).map { $0 * Float(pow(10, -5.0 / 20)) }
            let mic = filtered(played, [])
            gen.addSegment(mic: mic)
            loop.addSegment(mic: mic, loopback: filtered(played, [], delay: 20))
        }
        let g = try gen.result(), l = try loop.result()
        XCTAssertEqual(g.reference, .generated)
        XCTAssertEqual(l.reference, .loopback)
        XCTAssertEqual(g.response.meanLevel(in: 200...2000)!, -5, accuracy: 0.05)
        XCTAssertEqual(l.response.meanLevel(in: 200...2000)!, 0, accuracy: 0.05)
    }

    func testSNRAgainstKnownWhiteNoise() throws {
        let noise = PeriodicPinkNoise(sampleRate: fs, levelDBFS: -20)
        var a = MovingMicAverager(noise: noise)
        let n = Int(1.25 * fs)
        a.addBackground(gaussian(Int(1.5 * fs), dBFS: -70, seed: 1))
        for s in 0..<6 {
            let x = noise.samples(count: n, startingAt: s * n)
            let nz = gaussian(n, dBFS: -70, seed: UInt64(10 + s))
            a.addSegment(mic: zip(x, nz).map { $0 + $1 })
        }
        let r = try a.result()
        let q = r.quality
        // Pink signal vs white noise: SNR falls ~3 dB per octave towards the treble.
        let b = Dictionary(uniqueKeysWithValues: q.bandSNR.map { ($0.centerFrequency, $0.snrDB) })
        XCTAssertGreaterThan(b[125]!, b[8000]! + 15)
        XCTAssertEqual(q.noiseFloorDBFS!, -70, accuracy: 1.5, "in-band white noise ≈ its broadband level")
        XCTAssertNotNil(q.effectiveSNR)
        XCTAssertEqual(q.noiseSampleSeconds, 1.45, accuracy: 0.01)
        // The response itself is unaffected where the SNR is high.
        XCTAssertEqual(r.response.meanLevel(in: 100...1000)!, 0, accuracy: 0.1)
    }

    func testSilenceIsUnusable() throws {
        let noise = PeriodicPinkNoise(sampleRate: fs, levelDBFS: -20)
        var a = MovingMicAverager(noise: noise)
        a.addBackground(gaussian(Int(1.5 * fs), dBFS: -90, seed: 3))
        for s in 0..<3 { a.addSegment(mic: gaussian(Int(1.25 * fs), dBFS: -90, seed: UInt64(20 + s))) }
        let r = try a.result()
        XCTAssertEqual(r.quality.verdict, .fail)
        XCTAssertNil(r.quality.usableRange)
        XCTAssertTrue(r.quality.issues.contains { $0.code == .lowLevel && $0.severity == .fail })
    }

    func testOneShotAnalysisSplitsPreRoll() throws {
        let noise = PeriodicPinkNoise(sampleRate: fs, levelDBFS: -20)
        let pre = Int(1.5 * fs)
        let signal = [Float](repeating: 0, count: pre) + noise.samples(count: Int(5 * fs))
        let rec = zip(filtered(signal, []), gaussian(signal.count, dBFS: -80, seed: 9)).map { $0 + $1 }
        let r = try MovingMicAnalysis.analyze(recording: rec, preRollSamples: pre, noise: noise)
        XCTAssertGreaterThan(r.frameCount, 10)
        XCTAssertEqual(r.quality.verdict, .pass, r.quality.reasons.joined(separator: "; "))
        XCTAssertEqual(r.response.meanLevel(in: 100...10_000)!, 0, accuracy: 0.1)
    }

    func testSegmentSecondsForFrames() {
        let a = MovingMicAverager(noise: PeriodicPinkNoise(sampleRate: fs, levelDBFS: -30))
        XCTAssertEqual(a.segmentSeconds(frames: 2), (9600 + 32768 + 16384) / fs, accuracy: 1e-9)
    }
}

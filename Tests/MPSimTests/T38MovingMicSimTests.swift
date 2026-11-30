import MPCore
import MPMeasure
import XCTest
@testable import MPSim

/// T38: the moving-mic estimator against the simulator's exact spatial average.
final class T38MovingMicSimTests: XCTestCase {
    let fs = 48_000.0

    /// Runs a segmented capture like the wizard: a 1.5 s pre-roll, then `segments` play+record calls of
    /// `segmentSeconds` each, the noise continuing where the previous segment stopped.
    func capture(_ sim: MovingMicSimulation, level: Double = -20, segments: Int = 20, segmentSeconds: Double = 1.25,
                 loopback: Bool = false, config: MovingMicConfig = MovingMicConfig()) throws -> (MovingMicResult, Double) {
        let noise = PeriodicPinkNoise(sampleRate: fs, levelDBFS: level)
        var a = MovingMicAverager(noise: noise, config: config)
        a.addBackground(sim.backgroundNoise(count: Int(1.5 * fs), sampleRate: fs))
        let n = Int(segmentSeconds * fs)
        for s in 0..<segments {
            let play = noise.samples(count: n, startingAt: s * n)
            let rec = sim.process(play, sampleRate: fs, startTime: Double(s * n) / fs)
            a.addSegment(mic: rec, loopback: loopback ? play : nil)
        }
        return (try a.result(), Double(segments * n) / fs)
    }

    /// The truth on the estimator's grid: exact spatial average on the DFT bins, power-averaged over the same bands.
    func bandTruth(_ sim: MovingMicSimulation, grid: [Double], seconds: Double, components: ResponseComponents) -> FrequencyResponse {
        let noise = PeriodicPinkNoise(sampleRate: fs, levelDBFS: -20)
        let df = noise.binWidth
        let kmax = Int((grid.last! * pow(2, 1.0 / 24) / df).rounded(.up)) + 2
        let bins = (1...kmax).map { Double($0) * df }
        let dense = sim.spatialAverage(on: bins, sampleRate: fs, from: 0, to: seconds, components: components, steps: 240)
        let p = dense.magnitudeDB.map { pow(10, $0 / 10) }
        let mags = grid.map { f -> Double in
            var k0 = Int((f / pow(2, 1.0 / 24) / df).rounded(.up)), k1 = Int((f * pow(2, 1.0 / 24) / df).rounded(.down))
            if k1 - k0 + 1 < 3 { let c = Int((f / df).rounded()); k0 = c - 1; k1 = c + 1 }
            let w = (k0...k1).map { noise.linePower[$0] }
            let s = zip(k0...k1, w).reduce(0.0) { $0 + p[$1.0 - 1] * $1.1 }
            return 10 * log10(s / w.reduce(0, +))
        }
        return FrequencyResponse(frequencies: grid, magnitudeDB: mags)
    }

    func report(_ name: String, _ d: ResponseDeviation) {
        print(String(format: "T38 %@: max %.2f dB, rms %.2f dB", name, d.maxAbs, d.rms))
    }

    func testNoiseIsPeriodicPinkAndNeverAboveTheLevel() {
        let n = PeriodicPinkNoise(sampleRate: fs, levelDBFS: -30)
        XCTAssertEqual(n.period, 32768)
        let peak = n.cycle.reduce(Float(0)) { max($0, abs($1)) }
        XCTAssertLessThanOrEqual(Double(peak), pow(10, -30.0 / 20) + 1e-9)
        XCTAssertGreaterThan(Double(peak), pow(10, -30.0 / 20) * 0.999)
        XCTAssertLessThan(n.crestFactorDB, 11.5, "crest factor reduction")
        // Pink: −3 dB per octave between 100 Hz and 6.4 kHz (band power per octave constant).
        func octavePower(_ f: Double) -> Double {
            let k0 = Int(f / n.binWidth), k1 = Int(2 * f / n.binWidth)
            return (k0..<k1).reduce(0) { $0 + n.linePower[$1] }
        }
        XCTAssertEqual(10 * log10(octavePower(6400) / octavePower(100)), 0, accuracy: 0.2)
        XCTAssertEqual(n.linePower[0], 0, accuracy: 1e-12, "no DC")
        XCTAssertEqual(n.samples(count: 10, startingAt: n.period + 3), Array(n.cycle[3..<13]))
    }

    /// Static mic (one anchor), no room: the estimate equals the true response exactly in shape.
    func testStaticMicMatchesTruth() throws {
        var sys = SimScenario.bookshelfSmallRoom.system
        sys.room.tail = nil
        let sim = MovingMicSimulation(system: sys, anchorCount: 1)
        let (r, secs) = try capture(sim, segments: 6)
        let truth = bandTruth(sim, grid: r.response.frequencies, seconds: secs, components: .all)
        let d = r.response.deviation(from: truth, in: 30...16_000)!
        report("static", d)
        XCTAssertLessThan(d.maxAbs, 0.3)
        XCTAssertNil(r.response.phaseDeg, "magnitude only")
        XCTAssertEqual(r.reference, .generated)
    }

    /// Moving mic over six positions with modes, reflections and a reverberant tail: the estimate converges to the
    /// exact spatial average. Tolerance (stated in docs/app.md): ≤ 0.5 dB max and ≤ 0.2 dB RMS from 30 Hz to 16 kHz
    /// on the 1/12-octave grid, and after 1/6-octave smoothing (measured: 0.06 dB max, 0.02 dB RMS).
    func testMovingMicConvergesToTheSpatialAverage() throws {
        let sim = MovingMicSimulation(system: SimScenario.bookshelfSmallRoom.system, anchorCount: 6, lapSeconds: 12)
        let (r, secs) = try capture(sim)
        let truth = bandTruth(sim, grid: r.response.frequencies, seconds: secs, components: .all)
        let d = r.response.deviation(from: truth, in: 30...16_000)!
        report("moving 1/12", d)
        XCTAssertLessThan(d.maxAbs, 0.5)
        XCTAssertLessThan(d.rms, 0.2)
        let ds = r.response.smoothed(octaveFraction: 6).deviation(from: truth.smoothed(octaveFraction: 6), in: 30...16_000)!
        report("moving 1/6", ds)
        XCTAssertLessThan(ds.maxAbs, 0.5)
        // The anchors genuinely differ (so this is a real average, not one position).
        let a0 = bandTruth(MovingMicSimulation(system: sim.anchors[0], anchorCount: 1), grid: r.response.frequencies,
                           seconds: secs, components: .all)
        XCTAssertGreaterThan(a0.deviation(from: truth, in: 30...200)!.maxAbs, 2)
        XCTAssertGreaterThanOrEqual(r.frameCount, 40)
        XCTAssertEqual(r.quality.verdict, .pass, r.quality.reasons.joined(separator: "; "))
    }

    func testLoopbackReferenceGivesTheSameResponse() throws {
        var sys = SimScenario.bookshelfSmallRoom.system
        sys.room.tail = nil
        let sim = MovingMicSimulation(system: sys, anchorCount: 3)
        let (g, _) = try capture(sim, segments: 6)
        let (l, _) = try capture(sim, segments: 6, loopback: true)
        XCTAssertEqual(l.reference, .loopback)
        let d = l.response.deviation(from: g.response, in: 30...16_000)!
        XCTAssertLessThan(d.maxAbs, 0.05)
    }

    func testNoisyRoomReportsPerBandSNRAndUsableRange() throws {
        var sys = SimScenario.bookshelfSmallRoom.system
        sys.interface.noise = BackgroundNoise(colour: .pink, levelDBFS: -62)
        let sim = MovingMicSimulation(system: sys, anchorCount: 3)
        let (r, _) = try capture(sim, level: -40, segments: 8)
        let q = r.quality
        XCTAssertFalse(q.bandSNR.isEmpty)
        XCTAssertNotNil(q.noiseFloorDBFS)
        XCTAssertNotNil(r.snr)
        // Pink noise against pink signal through a speaker that rolls off below 55 Hz: the bass is the weak end.
        let snr31 = q.bandSNR.first { $0.centerFrequency == 31.25 }?.snrDB ?? 0
        let snr1k = q.bandSNR.first { $0.centerFrequency == 1000 }?.snrDB ?? 0
        XCTAssertLessThan(snr31, snr1k)
        XCTAssertNotNil(q.usableRange)
        if let u = q.usableRange { XCTAssertGreaterThan(u.lowerBound, 30) }
        XCTAssertFalse(q.unreliableBands.isEmpty)
        XCTAssertNil(q.recommendation, "a longer capture doesn't help an RTA, so no sweep advice")
        XCTAssertNil(q.irPeakToNoiseDB)
    }

    func testClippingFails() throws {
        var sys = SimScenario.bookshelfSmallRoom.system
        sys.interface.inputGainDB = 40
        let sim = MovingMicSimulation(system: sys, anchorCount: 2)
        let (r, _) = try capture(sim, level: -6, segments: 3)
        XCTAssertEqual(r.quality.verdict, .fail)
        XCTAssertTrue(r.quality.issues.contains { $0.code == .clipping })
    }

    func testTooShortThrows() {
        let noise = PeriodicPinkNoise(sampleRate: fs, levelDBFS: -30)
        var a = MovingMicAverager(noise: noise)
        a.addSegment(mic: [Float](repeating: 0.01, count: Int(0.5 * fs)))
        XCTAssertThrowsError(try a.result()) { e in
            XCTAssertEqual(e as? MovingMicError, .notEnoughSignal(frames: 0, required: 2))
        }
    }

    func testWeightsSumToOne() {
        let sim = MovingMicSimulation(system: SimScenario.idealFlat.system, anchorCount: 5, lapSeconds: 10)
        for t in stride(from: 0.0, to: 25, by: 0.37) {
            XCTAssertEqual(sim.weights(at: t).reduce(0, +), 1, accuracy: 1e-12)
        }
        XCTAssertEqual(sim.weights(at: 0)[0], 1, accuracy: 1e-12)
        XCTAssertEqual(sim.weights(at: 2)[1], 1, accuracy: 1e-12)
    }
}

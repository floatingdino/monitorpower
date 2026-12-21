import RTCore
import RTMeasure
import XCTest
@testable import RTSim

final class SimBehaviourTests: XCTestCase {
    let fs = SimTest.fs

    // MARK: Determinism

    func testSameSeedIsBitIdentical() {
        let s = SimScenario.bookshelfSmallRoom.system
        let a = s.process(SimTest.sweep.playback, sampleRate: fs)
        let b = s.process(SimTest.sweep.playback, sampleRate: fs)
        XCTAssertEqual(a, b)
        // Through a Codable round trip as well.
        let data = try! JSONEncoder().encode(s)
        let s2 = try! JSONDecoder().decode(SimulatedSystem.self, from: data)
        XCTAssertEqual(s2, s)
        XCTAssertEqual(s2.process(SimTest.sweep.playback, sampleRate: fs), a)
    }

    func testDifferentSeedChangesNoiseAndTail() {
        var s = SimScenario.bookshelfSmallRoom.system
        let a = s.process(SimTest.sweep.playback, sampleRate: fs)
        s.seed &+= 1
        let b = s.process(SimTest.sweep.playback, sampleRate: fs)
        XCTAssertNotEqual(a, b)
    }

    func testIdealSystemIsAnExactDelay() {
        let x = SimTest.sweep.playback
        let y = SimScenario.idealFlat.system.process(x, sampleRate: fs)
        XCTAssertEqual(y.count, x.count)
        XCTAssertEqual(Array(y[256...]), Array(x[0..<(x.count - 256)]))
        XCTAssertTrue(y[0..<256].allSatisfy { $0 == 0 })
    }

    func testScenarioLibraryIsCodableAndNamed() throws {
        let all = SimScenario.all
        XCTAssertGreaterThanOrEqual(all.count, 8)
        XCTAssertEqual(Set(all.map(\.name)).count, all.count)
        let data = try JSONEncoder().encode(all)
        let back = try JSONDecoder().decode([SimScenario].self, from: data)
        XCTAssertEqual(back, all)
        XCTAssertEqual(SimScenario.named("closedBackHeadphone")?.kind, .headphone)
        XCTAssertNil(SimScenario.named("nope"))
        for h in all where h.kind == .headphone { XCTAssertTrue(h.system.room.isAnechoic, h.name) }
    }

    // MARK: Latency

    func testLatencyRecovered() throws {
        for lat in [0.0, 1.0, 256, 1234, 4321] {
            var s = SimScenario.idealFlat.system
            s.interface.latencySamples = lat
            let res = try SimTest.measure(s)
            XCTAssertEqual(res.latencySamples, Int(lat), "latency \(lat)")
        }
        // Bookshelf room: direct sound still dominates the IR peak.
        let res = try SimTest.measure(SimScenario.bookshelfSmallRoom.system)
        XCTAssertEqual(res.latencySamples, 1234)
    }

    func testFractionalLatencyRecovered() throws {
        for lat in [500.25, 500.5, 777.8] {
            var s = SimScenario.idealFlat.system
            s.interface.latencySamples = lat
            let res = try SimTest.measure(s)
            print(String(format: "[RTSim] fractional latency %.2f -> measured %.3f", lat, res.fractionalLatencySamples))
            XCTAssertEqual(res.fractionalLatencySamples, lat, accuracy: 0.25)
        }
    }

    func testClockOffsetStretchesRecording() {
        // Two clicks 4 s apart; with +100 ppm the second arrives 4·48000·100e-6 = 19.2 samples late.
        var x = [Float](repeating: 0, count: 5 * Int(fs))
        x[1000] = 1; x[1000 + 4 * Int(fs)] = 1
        var s = SimulatedSystem(interface: AudioInterface(latencySamples: 10, clockOffsetPPM: 100))
        let y = s.process(x, sampleRate: fs)
        func peak(near i: Int) -> Double {
            let r = (i - 100)..<(i + 100)
            let k = r.max { abs(y[$0]) < abs(y[$1]) }!
            let a = Double(abs(y[k - 1])), b = Double(abs(y[k])), c = Double(abs(y[k + 1]))
            return Double(k) + 0.5 * (a - c) / (a - 2 * b + c)
        }
        let p1 = peak(near: 1010), p2 = peak(near: 1010 + 4 * Int(fs) + 19)
        // Capture sample n reads playback time (n − latency)/(1+ε) ⇒ click at 1000·(1+ε) + 10.
        XCTAssertEqual(p1, 1000 * (1 + 100e-6) + 10, accuracy: 0.3)
        XCTAssertEqual(p2 - p1, 4 * fs * (1 + 100e-6), accuracy: 0.3)
        // Zero offset: exact.
        s.interface.clockOffsetPPM = 0
        let z = s.process(x, sampleRate: fs)
        XCTAssertEqual(z[1010], 1)
    }

    // MARK: Quality verdicts

    func testNoisyScenarioTriggersLowSNR() throws {
        let res = try SimTest.measure(SimScenario.noisyEnvironment.system)
        print("[RTSim] noisy verdict \(res.quality.verdict): \(res.quality.reasons)")
        XCTAssertGreaterThanOrEqual(res.quality.verdict, .warn)
        XCTAssertTrue(res.quality.issues.contains { $0.code == .lowSNR })
        XCTAssertEqual(res.quality.rawNoiseFloorDBFS!, -38, accuracy: 1.0)
    }

    func testClippingScenarioTriggersClipping() throws {
        let res = try SimTest.measure(SimScenario.clippingInterface.system)
        XCTAssertEqual(res.quality.verdict, .fail)
        XCTAssertTrue(res.quality.issues.contains { $0.code == .clipping })
        XCTAssertGreaterThan(res.quality.clippedSampleCount, 0)
    }

    func testLowLevelIsFlagged() throws {
        var s = SimScenario.idealFlat.system
        s.interface.inputGainDB = -40
        let res = try SimTest.measure(s)
        XCTAssertTrue(res.quality.issues.contains { $0.code == .lowLevel })
    }

    func testNoiseFloorMatchesConfiguredLevel() throws {
        for colour in NoiseColour.allCases {
            var s = SimScenario.idealFlat.system
            s.interface.noise = BackgroundNoise(colour: colour, levelDBFS: -80)
            let res = try SimTest.measure(s)
            XCTAssertEqual(res.quality.rawNoiseFloorDBFS!, -80, accuracy: 0.5, "\(colour)")
        }
    }

    // MARK: Correction

    func testExactInverseCorrectionFlattensResonance() throws {
        let resonance = PEQFilter(kind: .peaking, frequency: 120, gainDB: 8, q: 4)
        var s = SimScenario.brightSpeaker.system
        s.loudspeaker.resonances.append(resonance)
        var inverse = resonance; inverse.gainDB = -8

        let before = try SimTest.measure(s)
        let after = try SimTest.measure(s, correction: [inverse])
        var without = s; without.loudspeaker.resonances.removeLast()
        let grid = after.response.frequencies
        let ref = without.trueResponse(on: grid, sampleRate: fs)

        let b = SimTest.deviation(before.response, ref, band: 80...180)
        let a = SimTest.deviation(after.response, ref, band: 80...180)
        print(String(format: "[RTSim] resonance before %.2f dB max, after %.3f dB max", b.maxAbs, a.maxAbs))
        XCTAssertGreaterThan(b.maxAbs, 7.5)
        XCTAssertLessThan(a.maxAbs, 0.05)
        // trueResponse with the correction agrees too.
        let corrected = s.trueResponse(on: grid, sampleRate: fs, correction: [inverse])
        XCTAssertLessThan(corrected.deviation(from: ref, in: 20...20_000)!.maxAbs, 1e-6)
        // A preamp shows up as a broadband offset.
        let pre = try SimTest.measure(s, correction: [inverse], preampDB: -6)
        XCTAssertEqual(SimTest.deviation(pre.response, ref, band: 100...10_000).mean, -6, accuracy: 0.02)
    }

    func testPreFilterClosureIsApplied() {
        let x = SimTest.sweep.playback
        let s = SimScenario.idealFlat.system
        let y = s.process(x, sampleRate: fs) { buf in for i in buf.indices { buf[i] *= 0.5 } }
        let ref = s.process(x.map { $0 * 0.5 }, sampleRate: fs)
        XCTAssertEqual(y, ref)
    }

    // MARK: Microphone

    func testMicColourationAppearsInMeasurementAndCalibrationRemovesIt() throws {
        let s = SimScenario.colouredMic.system
        let res = try SimTest.measure(s)
        let grid = res.response.frequencies
        let full = s.trueResponse(on: grid, sampleRate: fs)
        let noMic = s.trueResponse(on: grid, sampleRate: fs, components: .withoutMicrophone)
        let band = 30.0...18_000

        // Measured agrees with full truth, not with the mic-free truth.
        let dFull = SimTest.deviation(res.response, full, band: band)
        let dNoMic = SimTest.deviation(res.response, noMic, band: band)
        print(String(format: "[RTSim] coloured mic: vs full %.3f max, vs mic-free %.2f max", dFull.maxAbs, dNoMic.maxAbs))
        XCTAssertLessThan(dFull.maxAbs, 0.1)
        XCTAssertGreaterThan(dNoMic.maxAbs, 2.5)

        // The colouration is absent from the mic-free truth and equals the spec curve.
        let micOnly = full - noMic
        let spec = s.microphone.calibrationData(on: grid)
        let realisation = micOnly.deviation(from: spec, in: 20...20_000)!
        print(String(format: "[RTSim] mic FIR realisation error %.4f dB max", realisation.maxAbs))
        XCTAssertLessThan(realisation.maxAbs, 0.05)

        // Applying the calibration (subtract) recovers the mic-free truth.
        let calibrated = res.response - spec
        let dCal = SimTest.deviation(calibrated, noMic, band: band)
        print(String(format: "[RTSim] calibrated vs mic-free %.3f max", dCal.maxAbs))
        XCTAssertLessThan(dCal.maxAbs, 0.1)
    }

    // MARK: Nonlinearity

    func testHarmonicDistortionLevels() throws {
        // Flat speaker so the drive amplitude equals the sweep amplitude (−12 dBFS = 0.251).
        let nl = Nonlinearity(secondHarmonicPercent: 3, thirdHarmonicPercent: 1, referenceAmplitude: 0.5)
        let s = SimulatedSystem(loudspeaker: Loudspeaker(nonlinearity: nl), interface: AudioInterface(latencySamples: 100))
        let res = try SimTest.measure(s)
        let a = SimTest.sweep.amplitude
        let h2 = res.harmonics.first { $0.order == 2 }!.relativeLevel
        let h3 = res.harmonics.first { $0.order == 3 }!.relativeLevel
        let e2 = 20 * log10(0.03 * a / 0.5), e3 = 20 * log10(0.01 * (a / 0.5) * (a / 0.5))
        let m2 = h2.magnitude(at: 1000)!, m3 = h3.magnitude(at: 1000)!
        print(String(format: "[RTSim] H2 %.2f (exp %.2f) dB, H3 %.2f (exp %.2f) dB", m2, e2, m3, e3))
        XCTAssertEqual(m2, e2, accuracy: 0.5)
        XCTAssertEqual(m3, e3, accuracy: 0.5)
        // Linear response still matches truth closely (the H3 term adds ¾·a3·A² ≈ +0.07 dB to the
        // fundamental, which trueResponse deliberately ignores).
        let truth = s.trueResponse(on: res.response.frequencies, sampleRate: fs)
        let d = SimTest.deviation(res.response, truth, band: 30...18_000)
        print(String(format: "[RTSim] distorting linear vs truth: max %.3f @ %.0f Hz, mean %.3f", d.maxAbs, d.maxAbsFrequency, d.mean))
        XCTAssertLessThan(d.maxAbs, 0.25)
    }

    // MARK: Spatial averaging

    func testMultiplePositionsDifferAndAverageMatchesTruthAverage() throws {
        var base = SimScenario.bookshelfSmallRoom
        base.system.room.tail = nil
        base.system.interface.noise = nil
        base.system.microphone.selfNoiseDBFS = nil
        let positions = base.positions(count: 4)
        XCTAssertEqual(positions[0].system, base.system)
        XCTAssertEqual(positions.map(\.name), ["bookshelfSmallRoom@0", "bookshelfSmallRoom@1",
                                               "bookshelfSmallRoom@2", "bookshelfSmallRoom@3"])
        // Deterministic.
        XCTAssertEqual(base.positions(count: 4), positions)

        let results = try positions.map { try SimTest.measure($0.system, config: SimTest.ungated) }
        let grid = results[0].response.frequencies
        let truths = positions.map { $0.system.trueResponse(on: grid, sampleRate: fs, components: .early) }
        // Positions really differ.
        let spread = results[0].response.deviation(from: results[1].response, in: 30...5_000)!
        XCTAssertGreaterThan(spread.maxAbs, 2)
        // Speaker is identical at every position.
        for p in positions { XCTAssertEqual(p.system.loudspeaker, base.system.loudspeaker) }

        let measuredAvg = try MeasurementAnalyzer.average(results)
        let truthAvg = try ResponseAverager.average(truths)
        let d = SimTest.deviation(measuredAvg, truthAvg, band: 30...18_000)
        print(String(format: "[RTSim] spatial average: rms %.3f max %.3f", d.rms, d.maxAbs))
        XCTAssertLessThan(d.rms, 0.02)
        XCTAssertLessThan(d.maxAbs, 0.1)
    }

    // MARK: Performance

    func testFiveSecondSweepProcessesQuickly() {
        let sweep = LogSweep(config: SweepConfig(duration: 5))
        let s = SimScenario.bookshelfSmallRoom.system
        let t0 = Date()
        let y = s.process(sweep.playback, sampleRate: fs)
        let dt = Date().timeIntervalSince(t0)
        let drift = SimScenario.driftingClock.system
        let t1 = Date()
        _ = drift.process(sweep.playback, sampleRate: fs)
        let dt2 = Date().timeIntervalSince(t1)
        print(String(format: "[RTSim] 5 s sweep (%d samples): room %.3f s, drifting clock %.3f s", y.count, dt, dt2))
        XCTAssertEqual(y.count, sweep.playback.count)
        // Wall-clock bounds; shared CI runners are several times slower and noisier than a development Mac.
        let slack = ProcessInfo.processInfo.environment["CI"] != nil ? 3.0 : 1.0
        #if DEBUG
        XCTAssertLessThan(dt, 4.0 * slack); XCTAssertLessThan(dt2, 4.0 * slack)
        #else
        XCTAssertLessThan(dt, 0.5 * slack); XCTAssertLessThan(dt2, 0.5 * slack)
        #endif
    }
}

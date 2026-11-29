import MPCore
import XCTest
@testable import MPMeasure

final class SweepTests: XCTestCase {
    func testSweepLayoutAndLevel() {
        let cfg = SweepConfig(duration: 2, amplitudeDBFS: -6, leadingSilence: 0.5, trailingSilence: 0.5,
                              repeats: 3, interSweepGap: 0.25)
        let s = LogSweep(config: cfg)
        // Synchronised: L·f1 is an integer.
        XCTAssertEqual((s.rate * cfg.startFrequency).rounded(), s.rate * cfg.startFrequency, accuracy: 1e-9)
        XCTAssertEqual(s.duration, 2, accuracy: 0.2)
        XCTAssertEqual(s.leadingSamples, 24_000)
        XCTAssertEqual(s.playback.count, 24_000 + 3 * s.sweepSamples + 2 * 12_000 + 24_000)
        XCTAssertEqual(s.periodSamples, s.sweepSamples + 12_000)
        let peak = s.excitation.map(abs).max()!
        XCTAssertEqual(20 * log10(peak), -6, accuracy: 0.01)
        XCTAssertEqual(s.excitation.first!, 0, accuracy: 1e-12)
        XCTAssertEqual(s.playback[0], 0)
        XCTAssertEqual(s.playback.last!, 0)
    }

    func testInverseFilterProducesFlatDelta() {
        let s = LogSweep(config: SweepConfig(startFrequency: 20, endFrequency: 20_000, duration: 1))
        let d = DSP.fftConvolve(s.excitation, s.inverseFilter())
        let peak = Deconvolver.findPeak(in: d)
        XCTAssertEqual(peak.index, s.sweepSamples - 1)
        // Flat (±1 dB) well inside the band.
        let ir = ImpulseResponse(samples: d, sampleRate: 48_000, referenceIndex: peak.index)
        let r = ResponseExtractor.frequencyResponse(of: ir, windowing: .none, from: 80, to: 10_000, pointsPerOctave: 6)
        for m in r.magnitudeDB { XCTAssertEqual(m, 0, accuracy: 1.0) }
    }
}

final class AnalyzerAccuracyTests: XCTestCase {
    let fs = 48_000.0
    lazy var sweep = LogSweep(config: SweepConfig(duration: 2, amplitudeDBFS: -6,
                                                  leadingSilence: 0.5, trailingSilence: 0.5))

    func check(_ r: FrequencyResponse, tolDB: Double, tolDeg: Double?, lo: Double = 30, hi: Double = 18_000,
               file: StaticString = #filePath, line: UInt = #line,
               expected: (Double) -> (re: Double, im: Double)) {
        var worstDB = 0.0, worstDeg = 0.0
        for (i, f) in r.frequencies.enumerated() where f >= lo && f <= hi {
            let e = expected(f)
            worstDB = max(worstDB, abs(r.magnitudeDB[i] - Synth.dB(e)))
            if let p = r.phaseDeg { worstDeg = max(worstDeg, abs(Synth.phaseDiff(p[i], Synth.deg(e)))) }
        }
        XCTAssertLessThan(worstDB, tolDB, "worst magnitude error \(worstDB) dB", file: file, line: line)
        if let tolDeg { XCTAssertLessThan(worstDeg, tolDeg, "worst phase error \(worstDeg)°", file: file, line: line) }
    }

    func testIdentitySystem() throws {
        let res = try MeasurementAnalyzer.analyze(recording: sweep.playback, sweep: sweep)
        XCTAssertEqual(res.latencySamples, 0)
        check(res.response, tolDB: 0.05, tolDeg: 0.5) { _ in (1, 0) }
        XCTAssertEqual(res.quality.verdict, .pass, res.quality.reasons.joined(separator: "; "))
    }

    func testFIRWithDelayRecoveredExactly() throws {
        let taps = [1.0, 0.45, -0.2, 0.1, -0.05, 0.02]
        let rec = Synth.delay(Synth.fir(Synth.playback(sweep), taps), 1234)
        let res = try MeasurementAnalyzer.analyze(recording: rec, sweep: sweep)
        XCTAssertEqual(res.latencySamples, 1234)
        XCTAssertEqual(res.latencySeconds, 1234 / fs, accuracy: 0.5 / fs)
        check(res.response, tolDB: 0.2, tolDeg: 1.0) { Synth.firResponse(taps, f: $0, fs: self.fs) }
    }

    func testBiquadCascadeRecovered() throws {
        let p1 = Synth.Biquad.peak(f0: 1000, gainDB: 6, q: 2, fs: fs)
        let p2 = Synth.Biquad.peak(f0: 80, gainDB: -9, q: 4, fs: fs)
        let p3 = Synth.Biquad.peak(f0: 9000, gainDB: 4, q: 1, fs: fs)
        let rec = Synth.delay(p3.process(p2.process(p1.process(Synth.playback(sweep)))), 480)
        let res = try MeasurementAnalyzer.analyze(recording: rec, sweep: sweep)
        XCTAssertEqual(res.latencySamples, 480)
        check(res.response, tolDB: 0.2, tolDeg: 1.5) { f in
            let a = p1.response(f, fs: self.fs), b = p2.response(f, fs: self.fs), c = p3.response(f, fs: self.fs)
            let ab = (re: a.re * b.re - a.im * b.im, im: a.re * b.im + a.im * b.re)
            return (ab.re * c.re - ab.im * c.im, ab.re * c.im + ab.im * c.re)
        }
    }

    func testFrequencyDependentWindowIsAccurateOnCleanSystem() throws {
        let taps = [1.0, 0.45, -0.2, 0.1, -0.05, 0.02]
        let rec = Synth.delay(Synth.fir(Synth.playback(sweep), taps), 77)
        let cfg = AnalysisConfig(windowing: .frequencyDependent(FrequencyDependentWindow()))
        let res = try MeasurementAnalyzer.analyze(recording: rec, sweep: sweep, config: cfg)
        check(res.response, tolDB: 0.2, tolDeg: 1.0) { Synth.firResponse(taps, f: $0, fs: self.fs) }
    }

    func testFloatOverloadAndGrid() throws {
        var cfg = AnalysisConfig()
        cfg.pointsPerOctave = 12; cfg.minFrequency = 100; cfg.maxFrequency = 10_000
        let res = try MeasurementAnalyzer.analyze(recording: sweep.playback, sweep: sweep, config: cfg)
        XCTAssertEqual(res.response.frequencies.first!, 100, accuracy: 1e-9)
        XCTAssertEqual(res.response.frequencies.last!, 10_000, accuracy: 1e-6)
        XCTAssertEqual(res.response.count, Int(log2(100.0) * 12) + 2) // 79 grid points + appended end
    }

    func testLevelCalibrationModes() throws {
        let rec = Synth.playback(sweep).map { $0 * 0.5 }
        var cfg = AnalysisConfig(); cfg.minFrequency = 100; cfg.maxFrequency = 10_000; cfg.pointsPerOctave = 3
        let rel = try MeasurementAnalyzer.analyze(recording: rec, sweep: sweep, config: cfg)
        for m in rel.response.magnitudeDB { XCTAssertEqual(m, -6.0206, accuracy: 0.02) }
        cfg.level = LevelCalibration(mode: .dBFS)
        let fsr = try MeasurementAnalyzer.analyze(recording: rec, sweep: sweep, config: cfg)
        for m in fsr.response.magnitudeDB { XCTAssertEqual(m, -12.0206, accuracy: 0.02) }
        cfg.level = LevelCalibration(mode: .dBSPL(micSensitivityDBFS: -18), additionalOffsetDB: 1.5)
        let spl = try MeasurementAnalyzer.analyze(recording: rec, sweep: sweep, config: cfg)
        for m in spl.response.magnitudeDB { XCTAssertEqual(m, -12.0206 + 18 + 94 + 1.5, accuracy: 0.02) }
        XCTAssertEqual(spl.levelOffsetDB, -6 + 18 + 94 + 1.5, accuracy: 1e-9)
    }

    func testRepeatsAreSynchronouslyAveraged() throws {
        let cfg = SweepConfig(duration: 1, amplitudeDBFS: -6, leadingSilence: 0.5, trailingSilence: 0.5,
                              repeats: 4, interSweepGap: 0.3)
        let s4 = LogSweep(config: cfg)
        var c1 = cfg; c1.repeats = 1
        let s1 = LogSweep(config: c1)
        let p = Synth.Biquad.peak(f0: 500, gainDB: 5, q: 1.5, fs: fs)
        let sigma = 0.01
        let rec4 = Synth.add(Synth.delay(p.process(Synth.playback(s4)), 300),
                             Synth.noise(count: s4.playback.count, sigma: sigma, seed: 7))
        let rec1 = Synth.add(Synth.delay(p.process(Synth.playback(s1)), 300),
                             Synth.noise(count: s1.playback.count, sigma: sigma, seed: 7))
        let r4 = try MeasurementAnalyzer.analyze(recording: rec4, sweep: s4)
        let r1 = try MeasurementAnalyzer.analyze(recording: rec1, sweep: s1)
        XCTAssertEqual(r4.latencySamples, 300)
        check(r4.response, tolDB: 1.0, tolDeg: nil, lo: 50, hi: 10_000) { p.response($0, fs: self.fs) }
        // 4 repeats -> ~6 dB better SNR in every band.
        for (a, b) in zip(r4.quality.bandSNR, r1.quality.bandSNR) {
            XCTAssertEqual(a.snrDB - b.snrDB, 6.02, accuracy: 2.0, "band \(a.centerFrequency)")
        }
    }

    func testHarmonicDistortionSeparatedAndTHDEstimated() throws {
        // y = x + b·x²  -> 2nd harmonic amplitude ratio = b·A/2.
        let b = 0.2, A = sweep.amplitude
        let rec = Synth.playback(sweep).map { $0 + b * $0 * $0 }
        let res = try MeasurementAnalyzer.analyze(recording: rec, sweep: sweep)
        XCTAssertEqual(res.latencySamples, 0)
        // Linear response unaffected by distortion. (Above ~10 kHz the *digital* square law
        // aliases its 2nd harmonic past Nyquist, which is a test-system artefact, so stop at 8 kHz.)
        check(res.response, tolDB: 0.05, tolDeg: nil, lo: 30, hi: 8_000) { _ in (1, 0) }
        let expected = 20 * log10(b * A / 2)
        let h2 = try XCTUnwrap(res.harmonics.first { $0.order == 2 })
        for (f, m) in zip(h2.relativeLevel.frequencies, h2.relativeLevel.magnitudeDB) where f >= 50 && f <= 8000 {
            XCTAssertEqual(m, expected, accuracy: 0.5, "H2 at \(f) Hz")
        }
        let thd = try XCTUnwrap(res.thdPercent(at: 1000))
        XCTAssertEqual(thd, 100 * b * A / 2, accuracy: 0.5)
        // Higher harmonics are negligible for a pure square-law term.
        if let h3 = res.harmonics.first(where: { $0.order == 3 }) {
            let mid = h3.relativeLevel.magnitudeDB[h3.relativeLevel.count / 2]
            XCTAssertLessThan(mid, expected - 30)
        }
    }
}

final class LatencyTests: XCTestCase {
    func testCrossCorrelationFindsLatencyToTheSample() {
        let s = LogSweep(config: SweepConfig(duration: 1, leadingSilence: 0, trailingSilence: 0.5))
        let p = Synth.Biquad.peak(f0: 2000, gainDB: -6, q: 3, fs: 48_000)
        for d in [0, 1, 517, 4801] {
            var rec = Synth.delay(p.process(Synth.playback(s)), d)
            rec = Synth.add(rec, Synth.noise(count: rec.count, sigma: 0.01, seed: UInt64(d + 1)))
            let est = LatencyEstimator.estimate(reference: s.excitation, recording: rec, sampleRate: 48_000)
            XCTAssertEqual(est.samples, d)
            XCTAssertGreaterThan(est.peakToNoiseDB, 30)
        }
    }

    func testPlainCorrelationAlsoWorksForBroadbandDelay() {
        let s = LogSweep(config: SweepConfig(duration: 1, leadingSilence: 0, trailingSilence: 0.5))
        let rec = Synth.delay(Synth.playback(s), 2222).map { Float($0 * 0.3) }
        let est = LatencyEstimator.estimate(reference: s.excitation.map { Float($0) }, recording: rec,
                                            sampleRate: 48_000, whitened: false)
        XCTAssertEqual(est.samples, 2222)
        XCTAssertEqual(est.seconds, 2222 / 48_000, accuracy: 1e-5)
    }
}

final class WindowingTests: XCTestCase {
    let fs = 48_000.0
    lazy var sweep = LogSweep(config: SweepConfig(duration: 2, amplitudeDBFS: -6,
                                                  leadingSilence: 0.5, trailingSilence: 0.5))

    /// Direct sound + a 10 ms reflection at −6 dB (comb ripple ≈ +3.5/−6 dB).
    func roomRecording() -> [Double] {
        let x = Synth.playback(sweep)
        return Synth.add(Synth.delay(x, 100), Synth.delay(x, 580).map { $0 * 0.5 })
    }

    func ripple(_ r: FrequencyResponse, _ lo: Double, _ hi: Double) -> Double {
        let m = zip(r.frequencies, r.magnitudeDB).filter { $0.0 >= lo && $0.0 <= hi }.map(\.1)
        return m.max()! - m.min()!
    }

    func testShortGateRemovesReflection() throws {
        var cfg = AnalysisConfig(windowing: .gate(FixedGate(leftWidth: 0.002, rightWidth: 0.005)))
        let gated = try MeasurementAnalyzer.analyze(recording: roomRecording(), sweep: sweep, config: cfg)
        XCTAssertEqual(gated.latencySamples, 100)
        XCTAssertLessThan(ripple(gated.response, 2000, 18_000), 0.3)
        cfg.windowing = .gate(FixedGate())
        let full = try MeasurementAnalyzer.analyze(recording: roomRecording(), sweep: sweep, config: cfg)
        XCTAssertGreaterThan(ripple(full.response, 2000, 18_000), 8)
    }

    func testFrequencyDependentWindowKeepsRoomAtLowEndOnly() throws {
        let cfg = AnalysisConfig(windowing: .frequencyDependent(FrequencyDependentWindow(cycles: 15)))
        let r = try MeasurementAnalyzer.analyze(recording: roomRecording(), sweep: sweep, config: cfg)
        // 15 cycles ≥ 10 ms below 1.5 kHz: room comb visible at the low end...
        XCTAssertGreaterThan(ripple(r.response, 60, 400), 6)
        // ...but at high frequencies the window (< 2 ms) excludes the reflection.
        XCTAssertLessThan(ripple(r.response, 8000, 18_000), 0.5)
    }

    func testWindowShapes() {
        XCTAssertEqual(WindowShape.halfHann.weight(0), 1)
        XCTAssertEqual(WindowShape.halfHann.weight(0.5), 0.5, accuracy: 1e-12)
        XCTAssertEqual(WindowShape.halfHann.weight(1), 0, accuracy: 1e-12)
        XCTAssertEqual(WindowShape.tukey(taper: 0.5).weight(0.4), 1)
        XCTAssertEqual(WindowShape.tukey(taper: 0.5).weight(0.75), 0.5, accuracy: 1e-12)
        XCTAssertEqual(WindowShape.rectangular.weight(1), 1)
        XCTAssertEqual(WindowShape.rectangular.weight(1.01), 0)
        let ir = ImpulseResponse(samples: [Double](repeating: 1, count: 100), sampleRate: 1000, referenceIndex: 50)
        let g = FixedGate(leftWidth: 0.01, rightWidth: 0.02, leftShape: .rectangular, rightShape: .rectangular).apply(to: ir)
        XCTAssertEqual(g.samples.count, 31)
        XCTAssertEqual(g.referenceIndex, 10)
    }
}

final class QualityTests: XCTestCase {
    let fs = 48_000.0
    lazy var sweep = LogSweep(config: SweepConfig(duration: 2, amplitudeDBFS: -6,
                                                  leadingSilence: 0.5, trailingSilence: 0.5))

    func noisy(_ sigma: Double) -> [Double] {
        Synth.add(Synth.delay(Synth.playback(sweep), 200), Synth.noise(count: sweep.playback.count, sigma: sigma))
    }

    func testCleanPasses() throws {
        let r = try MeasurementAnalyzer.analyze(recording: noisy(1e-5), sweep: sweep)
        XCTAssertEqual(r.quality.verdict, .pass, r.quality.reasons.joined(separator: "; "))
        XCTAssertEqual(r.quality.clippedSampleCount, 0)
        XCTAssertEqual(r.quality.peakDBFS, -6, accuracy: 0.05)
        XCTAssertEqual(r.quality.rmsDBFS, -6, accuracy: 0.3)
        XCTAssertEqual(try XCTUnwrap(r.quality.noiseFloorDBFS), 20 * log10(1e-5 * 2.0.squareRoot()), accuracy: 0.5)
        XCTAssertEqual(r.quality.bandSNR.map(\.centerFrequency), [31.25, 62.5, 125, 250, 500, 1000, 2000, 4000, 8000, 16000])
        XCTAssertTrue(r.quality.bandSNR.allSatisfy { $0.snrDB > 60 })
    }

    func testSNREstimateTracksNoiseLevel() throws {
        // Equal energy per octave (log sweep) vs white noise: SNR falls ~3 dB/octave.
        let r = try MeasurementAnalyzer.analyze(recording: noisy(0.003), sweep: sweep)
        let snr = r.quality.bandSNR
        XCTAssertGreaterThan(snr[2].snrDB - snr[7].snrDB, 10) // 125 Hz vs 4 kHz: 5 octaves ≈ 15 dB
        XCTAssertLessThan(snr[2].snrDB - snr[7].snrDB, 20)
    }

    func testHighNoiseFails() throws {
        let r = try MeasurementAnalyzer.analyze(recording: noisy(0.1), sweep: sweep)
        XCTAssertEqual(r.quality.verdict, .fail)
        XCTAssertTrue(r.quality.issues.contains { $0.code == .lowSNR && $0.severity == .fail })
        XCTAssertEqual(r.latencySamples, 200) // still found thanks to processing gain
    }

    func testModerateNoiseWarns() throws {
        let r = try MeasurementAnalyzer.analyze(recording: noisy(0.01), sweep: sweep)
        XCTAssertEqual(r.quality.verdict, .warn, r.quality.reasons.joined(separator: "; "))
        XCTAssertTrue(r.quality.issues.contains { $0.code == .lowSNR })
    }

    func testClippingFails() throws {
        let rec = Synth.playback(sweep).map { max(-1, min(1, $0 * 3)) }
        let r = try MeasurementAnalyzer.analyze(recording: rec, sweep: sweep)
        XCTAssertEqual(r.quality.verdict, .fail)
        XCTAssertGreaterThan(r.quality.clippedSampleCount, 0)
        XCTAssertEqual(r.quality.issues.first?.code, .clipping)
        XCTAssertFalse(r.quality.reasons.isEmpty)
    }

    func testNearClipAndLowLevelWarn() throws {
        let hot = try MeasurementAnalyzer.analyze(recording: Synth.playback(sweep).map { $0 * 1.95 }, sweep: sweep)
        XCTAssertTrue(hot.quality.issues.contains { $0.code == .nearClipping && $0.severity == .warn })
        let quiet = try MeasurementAnalyzer.analyze(recording: Synth.playback(sweep).map { $0 * 0.005 }, sweep: sweep)
        XCTAssertTrue(quiet.quality.issues.contains { $0.code == .lowLevel && $0.severity == .warn })
    }

    func testMissingSweepFails() throws {
        let rec = Synth.noise(count: sweep.playback.count, sigma: 0.01)
        let r = try MeasurementAnalyzer.analyze(recording: rec, sweep: sweep)
        XCTAssertEqual(r.quality.verdict, .fail)
        XCTAssertTrue(r.quality.issues.contains { $0.code == .sweepNotFound || $0.code == .lowSNR })
    }

    func testTooShortThrows() {
        XCTAssertThrowsError(try MeasurementAnalyzer.analyze(recording: [Float](repeating: 0, count: 1000), sweep: sweep)) {
            guard case MeasurementError.recordingTooShort = $0 else { return XCTFail("wrong error \($0)") }
        }
    }
}

final class AveragingTests: XCTestCase {
    let f = [100.0, 1000, 10_000]

    func testPowerAverage() throws {
        let a = FrequencyResponse(frequencies: f, magnitudeDB: [0, 0, 0])
        let b = FrequencyResponse(frequencies: f, magnitudeDB: [6, -6, 0])
        let avg = try ResponseAverager.average([a, b], method: .power)
        XCTAssertEqual(avg.magnitudeDB[0], 10 * log10((1 + pow(10, 0.6)) / 2), accuracy: 1e-9)
        XCTAssertEqual(avg.magnitudeDB[1], 10 * log10((1 + pow(10, -0.6)) / 2), accuracy: 1e-9)
        XCTAssertEqual(avg.magnitudeDB[2], 0, accuracy: 1e-9)
        XCTAssertNil(avg.phaseDeg)
    }

    func testVectorAverageCancelsOutOfPhase() throws {
        let a = FrequencyResponse(frequencies: f, magnitudeDB: [0, 0, 0], phaseDeg: [0, 0, 90])
        let b = FrequencyResponse(frequencies: f, magnitudeDB: [0, 0, 0], phaseDeg: [180, 0, 90])
        let avg = try ResponseAverager.average([a, b], method: .vector)
        XCTAssertLessThan(avg.magnitudeDB[0], -100)
        XCTAssertEqual(avg.magnitudeDB[1], 0, accuracy: 1e-9)
        XCTAssertEqual(avg.phaseDeg![2], 90, accuracy: 1e-9)
        // Power average of the same inputs does not cancel.
        XCTAssertEqual(try ResponseAverager.average([a, b], method: .power).magnitudeDB[0], 0, accuracy: 1e-9)
    }

    func testLevelAlignment() throws {
        let shape = [3.0, 0, -2]
        let a = FrequencyResponse(frequencies: f, magnitudeDB: shape)
        let b = FrequencyResponse(frequencies: f, magnitudeDB: shape.map { $0 + 6 })
        let off = ResponseAverager.alignmentOffsets([a, b], alignment: .band(lower: 500, upper: 2000))
        XCTAssertEqual(off, [3, -3])
        let avg = try ResponseAverager.average([a, b], method: .power, alignment: .band(lower: 500, upper: 2000))
        for (m, s) in zip(avg.magnitudeDB, shape) { XCTAssertEqual(m, s + 3, accuracy: 1e-9) }
    }

    func testErrors() {
        let a = FrequencyResponse(frequencies: f, magnitudeDB: [0, 0, 0])
        let b = FrequencyResponse(frequencies: [1, 2], magnitudeDB: [0, 0])
        XCTAssertThrowsError(try ResponseAverager.average([]))
        XCTAssertThrowsError(try ResponseAverager.average([a, b]))
        XCTAssertThrowsError(try ResponseAverager.average([a, a], method: .vector)) {
            XCTAssertEqual($0 as? MeasurementError, .missingPhase)
        }
    }

    func testAveragingMeasuredPositions() throws {
        let s = LogSweep(config: SweepConfig(duration: 1, amplitudeDBFS: -6, leadingSilence: 0.3, trailingSilence: 0.3))
        let x = Synth.playback(s)
        let fs = 48_000.0
        let positions = [(-3.0, 120), (0.0, 200), (3.0, 333)].map { g, d in
            Synth.delay(Synth.Biquad.peak(f0: 300, gainDB: g, q: 2, fs: fs).process(x), d)
        }
        var cfg = AnalysisConfig(); cfg.minFrequency = 50; cfg.maxFrequency = 15_000; cfg.pointsPerOctave = 12
        let results = try positions.map { try MeasurementAnalyzer.analyze(recording: $0, sweep: s, config: cfg) }
        XCTAssertEqual(results.map(\.latencySamples), [120, 200, 333])
        let pAvg = try MeasurementAnalyzer.average(results, method: .power)
        let vAvg = try MeasurementAnalyzer.average(results, method: .vector)
        // Far from 300 Hz all three agree at 0 dB.
        for (i, fr) in pAvg.frequencies.enumerated() where fr > 5000 {
            XCTAssertEqual(pAvg.magnitudeDB[i], 0, accuracy: 0.1)
            XCTAssertEqual(vAvg.magnitudeDB[i], 0, accuracy: 0.1)
        }
        let i300 = pAvg.frequencies.firstIndex { $0 >= 300 }!
        let e = 10 * log10((pow(10, -0.3) + 1 + pow(10, 0.3)) / 3)
        XCTAssertEqual(pAvg.magnitudeDB[i300], e, accuracy: 0.15)
    }
}

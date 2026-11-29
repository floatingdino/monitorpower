import MPCore
import XCTest
@testable import MPMeasure

/// Synthetic coverage for the T19 noise / SNR / verdict behaviour (independent of the gitignored
/// hardware recordings).
final class NoiseQualityTests: XCTestCase {
    let fs = 48_000.0
    lazy var sweep = LogSweep(config: SweepConfig(duration: 2, amplitudeDBFS: -6,
                                                  leadingSilence: 0.5, trailingSilence: 0.5))

    /// Cascade of `order` one-pole low-pass sections at `fc`.
    func lowpass(_ x: [Double], fc: Double, order: Int) -> [Double] {
        let a = 1 - exp(-2 * Double.pi * fc / fs)
        var y = x
        for _ in 0..<order {
            var s = 0.0
            for i in y.indices { s += a * (y[i] - s); y[i] = s }
        }
        return y
    }

    func tones(_ count: Int, _ list: [(f: Double, a: Double)]) -> [Double] {
        (0..<count).map { n in list.reduce(0) { $0 + $1.a * sin(2 * .pi * $1.f * Double(n) / fs + $1.f) } }
    }

    func rumble(count: Int, rms: Double, seed: UInt64) -> [Double] {
        let r = lowpass(Synth.noise(count: count, sigma: 1, seed: seed), fc: 30, order: 4)
        let cur = DSP.rms(r[...])
        return r.map { $0 * rms / cur }
    }

    func clean(_ s: LogSweep) -> [Double] { Synth.delay(Synth.playback(s), 200) }

    func testDCOffsetAndDriftAreExcludedFromNoiseFloor() throws {
        let n = sweep.playback.count
        let white = Synth.noise(count: n, sigma: 1e-5, seed: 3)
        let drift = (0..<n).map { i -> Double in
            let t = Double(i) / fs
            return 0.003 + 0.004 * (Double(i) / Double(n) - 0.5) + 0.001 * sin(2 * .pi * 1.5 * t)
        }
        let rec = Synth.add(Synth.add(clean(sweep), white), drift)
        let q = try MeasurementAnalyzer.analyze(recording: rec, sweep: sweep).quality
        let whiteDB = 20 * log10(1e-5 * 2.0.squareRoot())
        XCTAssertEqual(try XCTUnwrap(q.noiseFloorDBFS), whiteDB, accuracy: 2, "in-band floor ignores DC + drift")
        XCTAssertGreaterThan(try XCTUnwrap(q.rawNoiseFloorDBFS), -55, "raw figure still shows DC + drift")
        XCTAssertEqual(try XCTUnwrap(q.dcOffset), 0.003, accuracy: 0.0015)
        XCTAssertGreaterThan(try XCTUnwrap(q.outOfBandNoiseDBFS), whiteDB + 30)
        let note = try XCTUnwrap(q.issues.first { $0.code == .dcOffset })
        XCTAssertEqual(note.severity, .pass, "DC is informational below the warn level")
        XCTAssertEqual(q.verdict, .pass, q.reasons.joined(separator: "; "))
        XCTAssertTrue(q.bandSNR.allSatisfy { $0.effectiveSNRDB > 60 })
        XCTAssertGreaterThan(q.noiseSampleSeconds, 0.6, "leading + trailing silence used")

        // Large DC becomes a warning.
        let hot = try MeasurementAnalyzer.analyze(recording: rec.map { $0 + 0.02 }, sweep: sweep).quality
        XCTAssertEqual(hot.issues.first { $0.code == .dcOffset }?.severity, .warn)
    }

    func testRandomMeanOfLoudNoiseIsNotReportedAsDC() throws {
        let rec = Synth.add(clean(sweep), Synth.noise(count: sweep.playback.count, sigma: 0.1))
        let q = try MeasurementAnalyzer.analyze(recording: rec, sweep: sweep).quality
        XCTAssertFalse(q.issues.contains { $0.code == .dcOffset }, q.reasons.joined(separator: "; "))
        XCTAssertNil(q.tonalNoise, "white noise has no tonal lines")
        XCTAssertNil(q.mainsHum)
    }

    func testLowFrequencyRumbleWarnsWithUsableRangeAndAdvice() throws {
        // −12 dBFS sweep, rumble (4-pole low-pass at 30 Hz) at −17 dBFS RMS: no clipping.
        var c = sweep.config
        c.amplitudeDBFS = -12
        let quiet = LogSweep(config: c)
        let n = quiet.playback.count
        let rec = Synth.add(Synth.add(clean(quiet), rumble(count: n, rms: 0.1, seed: 11)),
                            Synth.noise(count: n, sigma: 1e-5, seed: 12))
        let q = try MeasurementAnalyzer.analyze(recording: rec, sweep: quiet).quality
        XCTAssertEqual(q.verdict, .warn, q.reasons.joined(separator: "; "))
        XCTAssertFalse(q.unreliableBands.isEmpty)
        XCTAssertTrue(q.unreliableBands.allSatisfy { $0 < 100 }, "\(q.unreliableBands)")
        let range = try XCTUnwrap(q.usableRange)
        XCTAssertGreaterThan(range.lowerBound, 25)
        XCTAssertLessThan(range.lowerBound, 150)
        XCTAssertGreaterThanOrEqual(range.upperBound, 19_000)
        XCTAssertGreaterThan(try XCTUnwrap(q.lowFrequencyNoiseFraction), 0.9)
        XCTAssertTrue(q.issues.contains { $0.code == .lowFrequencyNoise })
        XCTAssertTrue(q.issues.contains { $0.code == .lowSNR && $0.severity == .warn })
        XCTAssertFalse(q.issues.contains { $0.severity == .fail })
        // Raw and effective SNR are both finite and clamped.
        for b in q.bandSNR {
            XCTAssertGreaterThanOrEqual(b.snrDB, BandSNR.floorDB)
            XCTAssertGreaterThanOrEqual(b.effectiveSNRDB, BandSNR.floorDB)
            // Processing gain (effective > raw) only for octaves entirely inside the sweep band.
            // T20: the default gate's right side became Tukey(0.5) (more window energy, so the
            // gain fell from ~9.3 to ~7.1 dB for this 2 s sweep); in the 16 kHz octave, which
            // extends past the sweep end, the remaining margin is eaten by the band-edge roll-off
            // (75.2 vs 77.1 dB). The old assertion only held there with the half-Hann gate.
            if b.snrDB > 0, b.centerFrequency * 2.0.squareRoot() <= quiet.config.endFrequency {
                XCTAssertGreaterThan(b.effectiveSNRDB, b.snrDB, "processing gain at \(b.centerFrequency)")
            }
        }

        // The recommendation is quantitatively right: re-measuring with the suggested sweep
        // brings the targeted bands to (about) the target.
        let rec0 = try XCTUnwrap(q.recommendation)
        XCTAssertGreaterThan(rec0.energyScale, 1)
        XCTAssertFalse(rec0.bands.isEmpty, "\(rec0)")
        XCTAssertGreaterThan(rec0.suggestedDuration, quiet.duration)
        var cfg = c
        cfg.duration = rec0.suggestedDuration
        let longer = LogSweep(config: cfg)
        let m = longer.playback.count
        let rec2 = Synth.add(Synth.add(clean(longer), rumble(count: m, rms: 0.1, seed: 21)),
                             Synth.noise(count: m, sigma: 1e-5, seed: 22))
        let q2 = try MeasurementAnalyzer.analyze(recording: rec2, sweep: longer).quality
        for f in rec0.bands {
            let b = try XCTUnwrap(q2.bandSNR.first { $0.centerFrequency == f })
            XCTAssertGreaterThan(b.effectiveSNRDB, rec0.targetSNRDB - 2, "band \(f) after following the advice")
        }
    }

    func testMainsHumIsIdentified() throws {
        let n = sweep.playback.count
        let hum = tones(n, [(50, 0.01), (150, 0.004), (250, 0.002)])
        let rec = Synth.add(Synth.add(clean(sweep), hum), Synth.noise(count: n, sigma: 1e-4, seed: 5))
        let q = try MeasurementAnalyzer.analyze(recording: rec, sweep: sweep).quality
        let h = try XCTUnwrap(q.mainsHum, q.reasons.joined(separator: "; "))
        XCTAssertEqual(h.fundamental, 50)
        XCTAssertTrue(h.harmonicOrders.contains(1) && h.harmonicOrders.contains(3), "\(h.harmonicOrders)")
        XCTAssertGreaterThan(h.fractionOfInBandNoise, 0.5)
        XCTAssertLessThan(h.noiseFloorWithoutHumDBFS, h.levelDBFS - 10)
        XCTAssertTrue(q.issues.contains { $0.code == .mainsHum })
        XCTAssertEqual(try XCTUnwrap(q.tonalNoise?.seriesFundamental), 50, accuracy: 1)

        // 60 Hz mains is told apart from 50 Hz.
        let hum60 = tones(n, [(60, 0.01), (180, 0.004)])
        let q60 = try MeasurementAnalyzer.analyze(recording: Synth.add(Synth.add(clean(sweep), hum60),
                                                                       Synth.noise(count: n, sigma: 1e-4, seed: 6)),
                                                  sweep: sweep).quality
        XCTAssertEqual(q60.mainsHum?.fundamental, 60)
    }

    func testMachineryTonesAreNotMistakenForMains() throws {
        // A motor at 1623 rpm (27.06 Hz): lines near but not on mains multiples (54.1, 297.7 Hz…).
        let n = sweep.playback.count
        let f0 = 27.06
        let motor = tones(n, [1, 2, 7, 9, 11].map { (f0 * Double($0), 0.003) })
        let rec = Synth.add(Synth.add(clean(sweep), motor), Synth.noise(count: n, sigma: 1e-4, seed: 9))
        let q = try MeasurementAnalyzer.analyze(recording: rec, sweep: sweep).quality
        XCTAssertNil(q.mainsHum, q.reasons.joined(separator: "; "))
        let t = try XCTUnwrap(q.tonalNoise)
        XCTAssertEqual(try XCTUnwrap(t.seriesFundamental), f0, accuracy: 0.5)
        XCTAssertTrue(q.issues.contains { $0.code == .tonalNoise })
    }

    func testNoiseAboveSignalInABandIsClampedNotSentinel() throws {
        // Signal low-passed hard at 300 Hz: above a few kHz the noise exceeds the signal.
        let rec = Synth.add(lowpass(clean(sweep), fc: 300, order: 8),
                            Synth.noise(count: sweep.playback.count, sigma: 1e-3, seed: 4))
        let q = try MeasurementAnalyzer.analyze(recording: rec, sweep: sweep).quality
        let top = try XCTUnwrap(q.bandSNR.last)
        XCTAssertLessThan(top.snrDB, -10, "noise ≥ signal → near the floor, not −3000 dB")
        XCTAssertEqual(top.effectiveSNRDB, BandSNR.floorDB, accuracy: 10)
        for b in q.bandSNR {
            XCTAssertTrue(b.snrDB.isFinite && b.effectiveSNRDB.isFinite)
            XCTAssertGreaterThanOrEqual(b.snrDB, BandSNR.floorDB)
            XCTAssertLessThanOrEqual(b.snrDB, BandSNR.ceilingDB)
            XCTAssertGreaterThanOrEqual(b.effectiveSNRDB, BandSNR.floorDB)
        }
        XCTAssertEqual(q.verdict, .fail, "unreliable high bands are not excused")
        XCTAssertTrue(q.unreliableBands.contains(16_000))
        XCTAssertLessThan(try XCTUnwrap(q.usableRange).upperBound, 4000)
        XCTAssertTrue(q.recommendation?.unreachableBands.contains(16_000) ?? false)
    }

    func testEffectiveSNRPredictsActualResponseError() throws {
        // Identity system + white noise: compare the predicted effective SNR with the measured
        // error power |H − 1|² of the reported (windowed) response, per octave.
        let sigma = 0.01
        let rec = Synth.add(clean(sweep), Synth.noise(count: sweep.playback.count, sigma: sigma, seed: 17))
        let res = try MeasurementAnalyzer.analyze(recording: rec, sweep: sweep)
        let r = res.response
        let ph = try XCTUnwrap(r.phaseDeg)
        // ≤ 8 kHz: the top octave also carries the known window droop near f2 (bias, not noise).
        for b in res.quality.bandSNR where b.centerFrequency >= 250 && b.centerFrequency <= 8000 {
            let lo = b.centerFrequency / 2.0.squareRoot(), hi = b.centerFrequency * 2.0.squareRoot()
            var err = 0.0, w = 0.0
            for i in r.frequencies.indices where r.frequencies[i] >= lo && r.frequencies[i] < hi {
                let m = pow(10, r.magnitudeDB[i] / 20), p = ph[i] * .pi / 180
                let df = r.frequencies[min(i + 1, r.count - 1)] - r.frequencies[max(i - 1, 0)]
                err += (pow(m * cos(p) - 1, 2) + pow(m * sin(p), 2)) * df
                w += df
            }
            let measured = -10 * log10(err / w)
            XCTAssertEqual(b.effectiveSNRDB, measured, accuracy: 2.5, "band \(b.centerFrequency)")
        }
    }

    func testEffectiveSNRScalesWithRepeats() throws {
        var c1 = sweep.config
        c1.interSweepGap = 0.3
        var c4 = c1
        c4.repeats = 4
        let s1 = LogSweep(config: c1), s4 = LogSweep(config: c4)
        let r1 = try MeasurementAnalyzer.analyze(recording: Synth.add(clean(s1), Synth.noise(count: s1.playback.count, sigma: 0.01, seed: 2)), sweep: s1)
        let r4 = try MeasurementAnalyzer.analyze(recording: Synth.add(clean(s4), Synth.noise(count: s4.playback.count, sigma: 0.01, seed: 2)), sweep: s4)
        for (a, b) in zip(r4.quality.bandSNR, r1.quality.bandSNR) where a.centerFrequency >= 125 {
            XCTAssertEqual(a.effectiveSNRDB - b.effectiveSNRDB, 6.02, accuracy: 2, "band \(a.centerFrequency)")
        }
    }

    func testThresholdsDecodeOldJSONWithDefaults() throws {
        let old = #"{"clipLevel":0.99,"nearClipDBFS":-1,"lowLevelWarnDBFS":-40,"lowLevelFailDBFS":-60,"snrWarnDB":30,"snrFailDB":10,"minIRPeakToNoiseDB":25}"#
        let t = try JSONDecoder().decode(QualityThresholds.self, from: Data(old.utf8))
        XCTAssertEqual(t.clipLevel, 0.99)
        XCTAssertEqual(t.effectiveSNRFailDB, QualityThresholds().effectiveSNRFailDB)
        let round = try JSONDecoder().decode(QualityThresholds.self, from: JSONEncoder().encode(t))
        XCTAssertEqual(round, t)
    }
}

final class OfflineAnalysisTests: XCTestCase {
    func testAnalyzesSavedWAVAndChecksPlayback() throws {
        let cfg = SweepConfig(duration: 1, amplitudeDBFS: -12, leadingSilence: 0.3, trailingSilence: 0.5)
        let s = LogSweep(config: cfg)
        let tail = [Float](repeating: 0, count: 4800) // capture longer than playback, like mpprobe
        let loop = (Synth.delay(Synth.playback(s), 100).map { Float($0 * 0.25) }) + tail
        let noisy = zip(Synth.delay(Synth.playback(s), 160), Synth.noise(count: s.playback.count, sigma: 1e-3))
            .map { Float($0 * 0.1 + $1) } + tail
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mpmeasure-offline-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let recURL = dir.appendingPathComponent("rec.wav"), pbURL = dir.appendingPathComponent("sweep.wav")
        try WAV.write(channels: [loop, noisy], sampleRate: cfg.sampleRate, to: recURL)
        try WAV.write(channels: [s.playback], sampleRate: cfg.sampleRate, to: pbURL)

        let out = try OfflineAnalysis.analyze(recordingURL: recURL, sweep: cfg, playbackURL: pbURL)
        XCTAssertEqual(out.map(\.channel), [0, 1])
        XCTAssertEqual(out[0].result.latencySamples, 100)
        XCTAssertEqual(out[1].result.latencySamples, 160)
        XCTAssertEqual(out[0].result.response.magnitude(at: 1000) ?? 0, 20 * log10(0.25), accuracy: 0.05)
        XCTAssertEqual(out[0].result.quality.verdict, .pass)

        var wrong = cfg
        wrong.amplitudeDBFS = -6
        XCTAssertThrowsError(try OfflineAnalysis.analyze(recordingURL: recURL, sweep: wrong, playbackURL: pbURL)) {
            guard case OfflineAnalysisError.sweepMismatch = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try OfflineAnalysis.analyze(recordingURL: recURL, sweep: cfg, channels: [2])) {
            XCTAssertEqual($0 as? OfflineAnalysisError, .channelOutOfRange(channel: 2, channelCount: 2))
        }
        var rate = cfg
        rate.sampleRate = 44_100
        XCTAssertThrowsError(try OfflineAnalysis.analyze(recordingURL: recURL, sweep: rate)) {
            guard case OfflineAnalysisError.sampleRateMismatch = $0 else { return XCTFail("\($0)") }
        }
    }
}

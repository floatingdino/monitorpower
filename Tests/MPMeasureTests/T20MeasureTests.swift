import Foundation
import MPCore
import XCTest
@testable import MPMeasure

/// T20: default gate, Codable quality report, loopback timing reference, SNR-gated harmonics,
/// `ResponseLevelAlignment` rename, MPCore helper consolidation.
final class T20MeasureTests: XCTestCase {
    let fs = 48_000.0
    lazy var sweep = LogSweep(config: SweepConfig(duration: 2, amplitudeDBFS: -6,
                                                  leadingSilence: 0.5, trailingSilence: 0.8))

    /// Equal up to vDSP rounding (vectorised sin/cos may differ in the last bits between calls).
    func assertClose(_ a: FrequencyResponse, _ b: FrequencyResponse, phase: Bool = true,
                     file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.frequencies, b.frequencies, file: file, line: line)
        let dm = zip(a.magnitudeDB, b.magnitudeDB).map { abs($0 - $1) }.max() ?? 0
        XCTAssertLessThan(dm, 1e-9, file: file, line: line)
        if phase, let pa = a.phaseDeg, let pb = b.phaseDeg {
            let dp = zip(pa, pb).map { abs(Synth.phaseDiff($0, $1)) }.max() ?? 0
            XCTAssertLessThan(dp, 1e-7, file: file, line: line)
        }
    }

    // MARK: (a) default gate

    func testDefaultGateIsTheRecommendedRoomGate() {
        let recommended = FixedGate(leftWidth: 0.125, rightWidth: 0.5, leftShape: .halfHann,
                                    rightShape: .tukey(taper: 0.5))
        XCTAssertEqual(FixedGate(), recommended)
        XCTAssertEqual(FixedGate.room, recommended)
        XCTAssertEqual(AnalysisConfig().windowing, .gate(recommended))
        XCTAssertEqual(FixedGate.legacyHalfHann.rightShape, .halfHann)
    }

    /// The reason for the change: a high-Q low-frequency mode keeps its true level with the Tukey
    /// tail, while the old half-Hann tail smeared it.
    func testDefaultGateResolvesHighQLowFrequencyModeBetterThanLegacy() throws {
        let mode = Synth.Biquad.peak(f0: 40, gainDB: 10, q: 12, fs: fs)
        let rec = mode.process(Synth.playback(sweep))
        func peakError(_ gate: FixedGate) throws -> Double {
            let r = try MeasurementAnalyzer.analyze(recording: rec, sweep: sweep,
                                                    config: AnalysisConfig(windowing: .gate(gate)))
            return abs(try XCTUnwrap(r.response.magnitude(at: 40)) - Synth.dB(mode.response(40, fs: fs)))
        }
        let newErr = try peakError(FixedGate()), oldErr = try peakError(.legacyHalfHann)
        XCTAssertLessThan(newErr, oldErr, "new \(newErr) dB vs legacy \(oldErr) dB")
        XCTAssertLessThan(newErr, 1.0)
    }

    // MARK: (b) Codable quality report

    func noisyResult() throws -> MeasurementResult {
        let rec = Synth.add(Synth.playback(sweep), Synth.noise(count: sweep.playback.count, sigma: 3e-3, seed: 5))
        return try MeasurementAnalyzer.analyze(recording: rec, sweep: sweep)
    }

    func testQualityReportRoundTripsThroughJSONWithStringVerdict() throws {
        let q = try noisyResult().quality
        XCTAssertFalse(q.bandSNR.isEmpty)
        let data = try JSONEncoder().encode(q)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["verdict"] as? String, q.verdict.name)
        XCTAssertEqual(json["schemaVersion"] as? Int, QualityReport.schemaVersion)
        if let first = (json["issues"] as? [[String: Any]])?.first {
            XCTAssertNotNil(first["severity"] as? String)
        }
        if let r = q.usableRange {
            let u = try XCTUnwrap(json["usableRange"] as? [String: Double])
            XCTAssertEqual(u["lowerBound"], r.lowerBound)
            XCTAssertEqual(u["upperBound"], r.upperBound)
        }
        XCTAssertNil(json["reasons"], "computed property is not part of the schema")
        let back = try JSONDecoder().decode(QualityReport.self, from: data)
        XCTAssertEqual(back, q)
    }

    func testQualityJSONDecodesOldIntegerVerdictsAndMissingKeys() throws {
        let old = #"""
        {"verdict": 1, "issues": [{"severity": 2, "code": "lowSNR", "message": "m"},
                                  {"severity": 0, "code": "dcOffset", "message": "n"}],
         "clippedSampleCount": 0, "peakDBFS": -10, "rmsDBFS": -15,
         "bandSNR": [{"centerFrequency": 1000, "snrDB": 40, "effectiveSNRDB": 50, "sweepScaleForTarget": 1}]}
        """#
        let q = try JSONDecoder().decode(QualityReport.self, from: Data(old.utf8))
        XCTAssertEqual(q.verdict, .warn)
        XCTAssertEqual(q.issues.map(\.severity), [.fail, .pass])
        XCTAssertEqual(q.bandSNR.first?.effectiveSNRDB, 50)
        XCTAssertNil(q.bandSNR.first?.noiseDBFS)
        XCTAssertNil(q.usableRange)
        XCTAssertEqual(q.unreliableBands, [])
        XCTAssertEqual(q.noiseSampleSeconds, 0)
        // Verdict alone, both encodings.
        XCTAssertEqual(try JSONDecoder().decode([QualityVerdict].self, from: Data(#"["fail", 0, "WARN"]"#.utf8)),
                       [.fail, .pass, .warn])
        XCTAssertEqual(String(decoding: try JSONEncoder().encode([QualityVerdict.warn]), as: UTF8.self), #"["warn"]"#)
        XCTAssertThrowsError(try JSONDecoder().decode([QualityVerdict].self, from: Data(#"["bad"]"#.utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode([QualityVerdict].self, from: Data("[7]".utf8)))
    }

    // MARK: (c) timing reference

    func testTimingReferenceReportsAcousticDelayAndAlignsPhase() throws {
        let electrical = 200, acoustic = 61
        let x = Synth.playback(sweep)
        let reference = Synth.delay(x.map { $0 * 0.25 }, electrical)
        let speaker = Synth.Biquad.peak(f0: 1000, gainDB: -4, q: 2, fs: fs)
        let mic = Synth.delay(speaker.process(x), electrical + acoustic)

        let plain = try MeasurementAnalyzer.analyze(recording: mic, sweep: sweep)
        XCTAssertNil(plain.timingReference)
        let r = try MeasurementAnalyzer.analyze(recording: mic, timingReference: reference, sweep: sweep)
        let t = try XCTUnwrap(r.timingReference)
        XCTAssertEqual(t.latencySamples, Double(electrical), accuracy: 0.6)
        XCTAssertEqual(t.acousticDelaySamples, Double(acoustic), accuracy: 0.6)
        XCTAssertEqual(r.acousticDelaySamples ?? 0, Double(acoustic), accuracy: 0.6)
        XCTAssertEqual(t.acousticDelaySeconds, Double(acoustic) / fs, accuracy: 1e-5)
        XCTAssertEqual(t.distanceMeters(), Double(acoustic) / fs * 343, accuracy: 0.01)
        XCTAssertGreaterThan(try XCTUnwrap(t.peakToNoiseDB), 40)
        XCTAssertFalse(r.quality.issues.contains { $0.code == .timingReferenceNotFound })
        // Magnitude and default phase are unchanged by the reference.
        assertClose(r.response, plain.response)
        XCTAssertEqual(r.latencySamples, plain.latencySamples)

        // Phase referenced to the loopback arrival keeps the acoustic delay.
        var cfg = AnalysisConfig()
        cfg.phaseReference = .timingReference
        let aligned = try MeasurementAnalyzer.analyze(recording: mic, timingReference: reference, sweep: sweep, config: cfg)
        assertClose(aligned.response, plain.response, phase: false)
        var worst = 0.0
        for (i, f) in aligned.response.frequencies.enumerated() where f >= 50 && f <= 10_000 {
            let expected = Synth.phaseDiff(-360 * f * t.acousticDelaySamples / fs, 0)
            let measuredDelayPhase = Synth.phaseDiff(aligned.response.phaseDeg![i], plain.response.phaseDeg![i])
            worst = max(worst, abs(Synth.phaseDiff(measuredDelayPhase, expected)))
        }
        XCTAssertLessThan(worst, 1, "phase vs acoustic delay, worst \(worst)°")
        // Without a reference, .timingReference behaves like .reference.
        let noRef = try MeasurementAnalyzer.analyze(recording: mic, sweep: sweep, config: cfg)
        assertClose(noRef.response, plain.response)

        // Float overload agrees.
        let rf = try MeasurementAnalyzer.analyze(recording: mic.map(Float.init), timingReference: reference.map(Float.init),
                                                 sweep: sweep)
        XCTAssertEqual(rf.timingReference?.acousticDelaySamples ?? 0, t.acousticDelaySamples, accuracy: 0.05)
    }

    func testMissingTimingReferenceIsFlagged() throws {
        let x = Synth.playback(sweep)
        let mic = Synth.delay(x, 100)
        let deadCable = Synth.noise(count: x.count, sigma: 1e-3, seed: 9)
        let r = try MeasurementAnalyzer.analyze(recording: mic, timingReference: deadCable, sweep: sweep)
        XCTAssertTrue(r.quality.issues.contains { $0.code == .timingReferenceNotFound }, r.quality.reasons.joined(separator: "; "))
        XCTAssertGreaterThanOrEqual(r.quality.verdict, .warn)
        XCTAssertThrowsError(try MeasurementAnalyzer.analyze(recording: mic, timingReference: Array(x.prefix(100)), sweep: sweep))
    }

    // MARK: (d) SNR-gated harmonics

    func testNoiseIsNotReportedAsDistortion() throws {
        // Linear system + background noise: before T20 the "harmonics" were the noise floor
        // (THD reported everywhere); now they are flagged and THD is withheld.
        let r = try noisyResult()
        let h2 = try XCTUnwrap(r.harmonics.first { $0.order == 2 })
        XCTAssertEqual(h2.noiseLimited.count, h2.relativeLevel.count)
        let limitedShare = Double(h2.noiseLimited.filter { $0 }.count) / Double(h2.noiseLimited.count)
        XCTAssertGreaterThan(limitedShare, 0.95, "share of H2 points flagged noise-limited")
        XCTAssertNotNil(h2.noiseFloor)
        XCTAssertNil(r.thdPercent(at: 1000))
        XCTAssertNil(h2.level(at: 1000))
        XCTAssertFalse(r.thdNoiseLimitedFrequencies.isEmpty)
        XCTAssertLessThan(try XCTUnwrap(r.thd).count, h2.relativeLevel.count / 10)
    }

    func testRealDistortionAboveTheNoiseIsStillReported() throws {
        let b = 0.2, A = sweep.amplitude
        let rec = Synth.add(Synth.playback(sweep).map { $0 + b * $0 * $0 },
                            Synth.noise(count: sweep.playback.count, sigma: 3e-3, seed: 5))
        let r = try MeasurementAnalyzer.analyze(recording: rec, sweep: sweep)
        let h2 = try XCTUnwrap(r.harmonics.first { $0.order == 2 })
        let expected = 20 * log10(b * A / 2)
        for (i, f) in h2.relativeLevel.frequencies.enumerated() where f >= 200 && f <= 3000 {
            XCTAssertFalse(h2.noiseLimited[i], "H2 at \(f) Hz flagged")
            XCTAssertEqual(h2.relativeLevel.magnitudeDB[i], expected, accuracy: 0.7, "H2 at \(f) Hz")
        }
        XCTAssertEqual(try XCTUnwrap(h2.level(at: 1000)), expected, accuracy: 0.7)
        XCTAssertEqual(try XCTUnwrap(r.thdPercent(at: 1000)), 100 * b * A / 2, accuracy: 0.5)
        // The noise floor sits well below the detected harmonic.
        let floor = try XCTUnwrap(h2.noiseFloor)
        XCTAssertLessThan(try XCTUnwrap(floor.magnitude(at: 1000)), expected - 10)
    }

    func testHarmonicGateThresholdIsConfigurableAndDecodesWithDefault() throws {
        var cfg = AnalysisConfig()
        cfg.thresholds.harmonicMinSNRDB = -100 // gate off: every point counts again
        let rec = Synth.add(Synth.playback(sweep), Synth.noise(count: sweep.playback.count, sigma: 3e-3, seed: 5))
        let r = try MeasurementAnalyzer.analyze(recording: rec, sweep: sweep, config: cfg)
        XCTAssertNotNil(r.thdPercent(at: 1000))
        XCTAssertTrue(r.thdNoiseLimitedFrequencies.isEmpty)
        let t = try JSONDecoder().decode(QualityThresholds.self, from: Data("{}".utf8))
        XCTAssertEqual(t.harmonicMinSNRDB, 10)
    }

    // MARK: (e) LevelAlignment rename

    @available(*, deprecated)
    func testOldLevelAlignmentNameIsAnAlias() throws {
        XCTAssertTrue(MPMeasure.LevelAlignment.self == ResponseLevelAlignment.self)
        let a = FrequencyResponse(frequencies: [100, 1000], magnitudeDB: [0, 0])
        let b = FrequencyResponse(frequencies: [100, 1000], magnitudeDB: [6, 6])
        let old: MPMeasure.LevelAlignment = .band(lower: 50, upper: 2000)
        let new: ResponseLevelAlignment = .band(lower: 50, upper: 2000)
        XCTAssertEqual(try ResponseAverager.average([a, b], alignment: old),
                       try ResponseAverager.average([a, b], alignment: new))
    }

    // MARK: (f) MPCore helpers

    /// `FrequencyResponse.wrapPhase` replaced MPMeasure's private `DSP.wrapDegrees`; this is the
    /// removed implementation, compared over a dense range including the ±180° edges.
    func testMPCoreWrapPhaseIsIdenticalToTheRemovedHelper() {
        func oldWrap(_ d: Double) -> Double {
            var x = d.truncatingRemainder(dividingBy: 360)
            if x <= -180 { x += 360 }
            if x > 180 { x -= 360 }
            return x
        }
        var values = stride(from: -2000.0, through: 2000.0, by: 0.37).map { $0 }
        values += [-540, -180, 180, 540, 0, -0.0, 360, -360, 1e9, -1e9, 179.9999999, -179.9999999]
        for v in values { XCTAssertEqual(FrequencyResponse.wrapPhase(v), oldWrap(v), "\(v)") }
    }
}

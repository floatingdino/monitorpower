import MPCore
import XCTest
@testable import MPMeasure

/// Regression tests against real hardware captures in `measurements/` (gitignored; skipped when
/// absent). Captures come from `mpprobe` with `MPPROBE_SAVE`: `rec-<stamp>-<level>dBFS.wav`
/// (ch 0 = Scarlett out 1 → in 1 cable loopback, ch 1 = EMM-6 at the listening position) and the
/// exact playback `sweep-<stamp>.wav` (20 Hz–22 kHz log sweep, default silences, 1 repeat).
final class RecordingRegressionTests: XCTestCase {
    struct Capture {
        var recording: URL
        var playback: URL
        var config: SweepConfig
    }

    static var measurementsDir: URL {
        URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("measurements")
    }

    /// Finds rec/sweep pairs and reconstructs each sweep configuration from the saved playback
    /// (lead and sweep length) and the file name (level). `OfflineAnalysis` then verifies the
    /// regenerated playback against the file sample by sample.
    func captures() throws -> [Capture] {
        let dir = Self.measurementsDir
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else {
            throw XCTSkip("no measurements/ directory (hardware captures are not in git)")
        }
        var out: [Capture] = []
        for name in names.sorted() where name.hasPrefix("rec-") && name.hasSuffix("dBFS.wav") {
            let body = name.dropFirst(4).dropLast(8) // "<stamp>-<level>"
            guard let dash = body.firstIndex(of: "-"), let level = Double(body[body.index(after: dash)...]) else { continue }
            let stamp = body[..<dash]
            let pbURL = dir.appendingPathComponent("sweep-\(stamp).wav")
            guard FileManager.default.fileExists(atPath: pbURL.path) else { continue }
            let pb = try WAV.read(url: pbURL)
            let x = pb.channels[0]
            guard let first = x.firstIndex(where: { $0 != 0 }), let last = x.lastIndex(where: { $0 != 0 }) else { continue }
            let lead = first - 1, ns = last - lead + 2 // x[0] and x[ns-1] of a faded sweep are exactly 0
            let cfg = SweepConfig(startFrequency: 20, endFrequency: 22_000, duration: Double(ns) / pb.sampleRate,
                                  sampleRate: pb.sampleRate, amplitudeDBFS: level,
                                  leadingSilence: Double(lead) / pb.sampleRate)
            out.append(Capture(recording: dir.appendingPathComponent(name), playback: pbURL, config: cfg))
        }
        if out.isEmpty { throw XCTSkip("no rec-*/sweep-* capture pairs in measurements/") }
        return out
    }

    func analyze(_ c: Capture) throws -> [OfflineChannelResult] {
        try OfflineAnalysis.analyze(recordingURL: c.recording, sweep: c.config, playbackURL: c.playback)
    }

    func testLoopbackChannelPassesAndIsFlat() throws {
        for c in try captures() {
            let r = try analyze(c)[0].result
            let q = r.quality
            let ctx = "\(c.recording.lastPathComponent): \(q.reasons.joined(separator: "; "))"
            XCTAssertEqual(q.verdict, .pass, ctx)
            // In-band floor far below the pre-T19 figure (which counted DC + infrasonic drift).
            let raw = try XCTUnwrap(q.rawNoiseFloorDBFS), floor = try XCTUnwrap(q.noiseFloorDBFS)
            XCTAssertLessThan(floor, raw - 10, ctx)
            XCTAssertLessThan(floor, -70, ctx)
            XCTAssertTrue(q.unreliableBands.isEmpty && q.marginalBands.isEmpty, ctx)
            let range = try XCTUnwrap(q.usableRange, ctx)
            XCTAssertLessThanOrEqual(range.lowerBound, 25)
            XCTAssertGreaterThanOrEqual(range.upperBound, 20_000)
            XCTAssertTrue(q.bandSNR.allSatisfy { $0.effectiveSNRDB > 50 }, ctx)
            // Flat ±0.5 dB from 32 Hz to 16 kHz at about −12 dB loop gain.
            let fr = r.response.smoothed(octaveFraction: 3)
            let mags = zip(fr.frequencies, fr.magnitudeDB).filter { $0.0 >= 32 && $0.0 <= 16_000 }.map(\.1)
            let mid = (mags.max()! + mags.min()!) / 2
            XCTAssertEqual(mid, -12, accuracy: 1.5, ctx)
            XCTAssertLessThanOrEqual(mags.max()! - mid, 0.5, ctx)
            XCTAssertLessThanOrEqual(mid - mags.min()!, 0.5, ctx)
        }
    }

    func testMicChannelWarnsWithLowBandsFlagged() throws {
        for c in try captures() {
            let results = try analyze(c)
            guard results.count > 1 else { continue }
            let r = results[1].result
            let q = r.quality
            let ctx = "\(c.recording.lastPathComponent): \(q.reasons.joined(separator: "; "))"
            XCTAssertEqual(q.verdict, .warn, "warn, not fail: only the lowest bands are poor. \(ctx)")
            XCTAssertFalse(q.unreliableBands.isEmpty, ctx)
            XCTAssertTrue(q.unreliableBands.allSatisfy { $0 < 100 }, ctx)
            let range = try XCTUnwrap(q.usableRange, ctx)
            XCTAssertGreaterThan(range.lowerBound, 40, ctx)
            XCTAssertLessThan(range.lowerBound, 160, ctx)
            XCTAssertGreaterThanOrEqual(range.upperBound, 16_000, ctx)
            // Band SNRs are clamped, never sentinels.
            XCTAssertTrue(q.bandSNR.allSatisfy { $0.snrDB >= BandSNR.floorDB && $0.effectiveSNRDB >= BandSNR.floorDB }, ctx)
            // Noise identified as low-frequency (rumble and/or hum / machinery tones).
            XCTAssertGreaterThan(try XCTUnwrap(q.lowFrequencyNoiseFraction), 0.8, ctx)
            XCTAssertTrue(q.issues.contains { $0.code == .lowFrequencyNoise }, ctx)
            XCTAssertTrue(q.mainsHum != nil || q.tonalNoise != nil, ctx)
            // Actionable advice for the failing LF bands.
            let rec = try XCTUnwrap(q.recommendation, ctx)
            XCTAssertEqual(rec.targetSNRDB, AnalysisConfig().thresholds.effectiveSNRFailDB)
            XCTAssertTrue(rec.energyScale > 1 || !rec.unreachableBands.isEmpty, ctx)
            // Mic arrives after the cable loopback (acoustic path ≈ 0.45 m).
            let loop = results[0].result
            XCTAssertGreaterThan(r.latencySamples - loop.latencySamples, 20)
            XCTAssertLessThan(r.latencySamples - loop.latencySamples, 150)
        }
    }

    /// The first capture (2026-11-29, stamp 1795954494): the mic noise is a 27.06 Hz machinery
    /// harmonic series plus rumble, not mains hum.
    func testFirstCaptureNoiseIsMachineryNotMains() throws {
        guard let c = try captures().first(where: { $0.recording.lastPathComponent.contains("1795954494") }) else {
            throw XCTSkip("capture 1795954494 not present")
        }
        let q = try analyze(c)[1].result.quality
        XCTAssertNil(q.mainsHum, q.reasons.joined(separator: "; "))
        XCTAssertEqual(try XCTUnwrap(q.tonalNoise?.seriesFundamental), 27.06, accuracy: 0.3)
    }
}

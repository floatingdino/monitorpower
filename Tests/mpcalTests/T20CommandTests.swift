import Foundation
import MPCore
import MPFit
import MPMeasure
import MPProfile
import XCTest
@testable import mpcal

/// T20: mpcal on the new library APIs — quality details, loopback timing reference, usable-range
/// fit clamp, preamp compensation, trash-by-default delete, per-channel REW export.
final class T20CommandTests: MPCalTestCase {
    let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 24)

    func writeDocument(_ name: String, level: Double = 0, usable: ClosedRange<Double>? = nil) throws -> String {
        var doc = MeasurementDocument(source: "synthetic", response: FrequencyResponse(frequencies: grid,
                                                                                       magnitudeDB: grid.map { _ in level }))
        if let usable {
            doc.quality = QualitySummary(QualityReport(verdict: .warn, issues: [], clippedSampleCount: 0, peakDBFS: -10,
                                                       rmsDBFS: -15, usableRange: usable, unreliableBands: [31.25]))
        }
        let p = path(name)
        try doc.write(to: URL(fileURLWithPath: p))
        return p
    }

    func saveProfile(name: String, preampDB: Double) throws -> Profile {
        try ProfileStore(directory: store, trash: MPCalEnvironment.trash)
            .save(Profile(name: name, filters: [PEQFilter(kind: .peaking, frequency: 1000, gainDB: -6, q: 1)],
                          preampDB: preampDB))
    }

    // MARK: quality summary

    func testQualitySummaryMapsTheFullReportAndDecodesOldDocuments() throws {
        let rec = Synth.noisySweepRecording()
        let result = try MeasurementAnalyzer.analyze(recording: rec.recording, sweep: rec.sweep)
        let q = QualitySummary(result.quality)
        XCTAssertEqual(q.verdict, result.quality.verdict.name)
        XCTAssertEqual(q.usableRange?.low, result.quality.usableRange?.lowerBound)
        XCTAssertEqual(q.bandSNR.map(\.effectiveSNRDB), result.quality.bandSNR.map(\.effectiveSNRDB))
        XCTAssertEqual(q.unreliableBands, result.quality.unreliableBands)
        XCTAssertEqual(q.recommendation, result.quality.recommendation)
        XCTAssertEqual(q.dcOffset, result.quality.dcOffset)
        let back = try CalJSON.decoder().decode(QualitySummary.self, from: CalJSON.encoder().encode(q))
        XCTAssertEqual(back, q)

        let old = #"{"verdict":"warn","issues":[],"clippedSampleCount":0,"peakDBFS":-20,"rmsDBFS":-25,"bandSNR":[{"centerFrequency":1000,"snrDB":40}]}"#
        let o = try CalJSON.decoder().decode(QualitySummary.self, from: Data(old.utf8))
        XCTAssertNil(o.usableRange)
        XCTAssertNil(o.bandSNR[0].effectiveSNRDB)
        XCTAssertEqual(MeasurementPipeline.qualityDetails(o), ["Usable range: none"])
    }

    func testMeasureAndAnalyzeSurfaceQualityDetails() throws {
        audio.process = { s in zip(s, Synth.noise(count: s.count, sigma: 2e-3)).map { $0 + $1 } }
        let save = path("m.json"), wav = path("m.wav")
        let r = mpcal(["measure", "--output", "Fake Loop", "--out-channel", "0", "--input", "Fake Loop", "--in-channel", "0",
                       "--loopback-channel", "1", "--level=-30", "--duration", "1", "--save", save, "--save-wav", wav])
        XCTAssertEqual(r.code, 0, r.err)
        for needle in ["Effective SNR (dB):", "Usable range:", "DC offset:", "Delay vs loopback:"] {
            XCTAssertTrue(r.out.contains(needle), "missing \(needle) in:\n\(r.out)")
        }
        let doc = try MeasurementDocument.load(save)
        XCTAssertNotNil(doc.quality?.usableRange)
        XCTAssertTrue(doc.quality?.bandSNR.allSatisfy { $0.effectiveSNRDB != nil } ?? false)
        XCTAssertEqual(try XCTUnwrap(doc.acousticDelayFractionalSamples), 0, accuracy: 0.5, "fake: same delay on both channels")
        XCTAssertEqual(try XCTUnwrap(doc.loopbackLatencySamples), 128, accuracy: 0.5)

        let j = try mpcal(["analyze", "--recording", wav, "--channel", "0", "--loopback-channel", "1",
                           "--sweep-config", save, "--json"]).json()
        let quality = try XCTUnwrap(j["quality"] as? [String: Any])
        XCTAssertNotNil(quality["usableRange"])
        XCTAssertNotNil(quality["dcOffset"])
        XCTAssertNotNil((quality["bandSNR"] as? [[String: Any]])?.first?["effectiveSNRDB"])
        XCTAssertNotNil(j["acousticDelayFractionalSamples"])
    }

    /// The real capture (gitignored): mic channel 1 against the cable loopback on channel 0.
    func testAnalyzeRealCaptureWithLoopbackTimingReference() throws {
        let dir = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("measurements")
        let wav = dir.appendingPathComponent("rec-1795954494--12dBFS.wav")
        guard FileManager.default.fileExists(atPath: wav.path) else { throw XCTSkip("measurements/ capture not present") }
        // analyze's defaults match the probe recordings (20 Hz–22 kHz, 3 s, −12 dBFS, 0.5 s lead).
        let r = mpcal(["analyze", "--recording", wav.path, "--channel", "1", "--loopback-channel", "0"])
        XCTAssertEqual(r.code, 0, r.err)
        for needle in ["Usable range:", "Unreliable bands:", "Recommendation:", "Tonal noise:", "harmonic series of 27",
                       "DC offset:", "Delay vs loopback: 60."] {
            XCTAssertTrue(r.out.contains(needle), "missing \(needle) in:\n\(r.out)")
        }
    }

    // MARK: fit clamps to the usable range

    func testFitClampsBandToUsableRange() throws {
        let m = try writeDocument("noisy.json", usable: 120...9_000)
        let r = mpcal(["fit", "--measurement", m, "--target", "flat", "--preset", "generic", "--fmin", "20", "--fmax", "16000", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertTrue(r.err.contains("Fit band clamped to the measurement's usable range"), r.err)
        let j = try r.json()
        let cfg = try XCTUnwrap(j["config"] as? [String: Any])
        XCTAssertEqual(cfg["fmin"] as? Double, 120)
        XCTAssertEqual(cfg["fmax"] as? Double, 9_000)
        let clamp = try XCTUnwrap(j["usableRangeClamp"] as? [String: Any])
        XCTAssertEqual(clamp["requestedMin"] as? Double, 20)
        XCTAssertEqual(clamp["fittedMax"] as? Double, 9_000)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(j["bandMin"] as? Double), 120 * 0.99)

        let ignored = mpcal(["fit", "--measurement", m, "--target", "flat", "--preset", "generic", "--fmin", "20",
                             "--fmax", "16000", "--ignore-usable-range", "--json"])
        XCTAssertEqual(ignored.code, 0, ignored.err)
        XCTAssertTrue(ignored.err.contains("although only"), ignored.err)
        let cfg2 = try XCTUnwrap(try ignored.json()["config"] as? [String: Any])
        XCTAssertEqual(cfg2["fmin"] as? Double, 20)
        XCTAssertNil(try ignored.json()["usableRangeClamp"])

        // Inside the usable range already: no clamp, no note. No quality data (imported table): no clamp.
        let inside = mpcal(["fit", "--measurement", m, "--target", "flat", "--preset", "generic", "--fmin", "200", "--fmax", "5000"])
        XCTAssertFalse(inside.err.contains("clamped"), inside.err)
        let plain = try writeDocument("plain.json")
        XCTAssertFalse(mpcal(["fit", "--measurement", plain, "--target", "flat"]).err.contains("clamped"))

        // No overlap → refused.
        let disjoint = try writeDocument("disjoint.json", usable: 30...60)
        let bad = mpcal(["fit", "--measurement", disjoint, "--target", "flat", "--preset", "generic", "--fmin", "100", "--fmax", "1000"])
        XCTAssertEqual(bad.code, 1)
        XCTAssertTrue(bad.err.contains("does not overlap"), bad.err)
    }

    func testClampHelperUsesOnlyFitConfigBandFields() throws {
        var c = FitConfig()
        c.fmin = 20; c.fmax = 20_000
        let clamp = try XCTUnwrap(try FitCommand.clamp(&c, to: 50...15_000))
        XCTAssertEqual(c.fmin, 50); XCTAssertEqual(c.fmax, 15_000)
        XCTAssertEqual(clamp.requestedMin, 20)
        XCTAssertNil(try FitCommand.clamp(&c, to: 10...30_000))
    }

    // MARK: preamp compensation

    func testVerifyCompensatesProfilePreamp() throws {
        _ = try saveProfile(name: "Live", preampDB: -6)
        let m = try writeDocument("live.json", level: -6)
        let plain = try mpcal(["verify", "--measurement", m, "--target", "flat", "--json"]).json()
        XCTAssertEqual(try XCTUnwrap(plain["targetOffsetDB"] as? Double), -6, accuracy: 1e-6)
        let r = mpcal(["verify", "--measurement", m, "--target", "flat", "--compensate-preamp", "Live", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        let j = try r.json()
        XCTAssertEqual(try XCTUnwrap(j["targetOffsetDB"] as? Double), 0, accuracy: 1e-6)
        let c = try XCTUnwrap(j["preampCompensation"] as? [String: Any])
        XCTAssertEqual(c["preampDB"] as? Double, -6)
        XCTAssertEqual(c["responseOffsetDB"] as? Double, 6)
        XCTAssertTrue(mpcal(["verify", "--measurement", m, "--target", "flat", "--compensate-preamp", "Live"]).out
            .contains("Preamp compensated"))
        XCTAssertEqual(mpcal(["verify", "--measurement", m, "--target", "flat", "--compensate-preamp", "Nobody"]).code, 1)
    }

    func testMeasureCompensatesPreampWithinTheSafetyLimit() throws {
        _ = try saveProfile(name: "Live", preampDB: -6)
        // Dry run: −20 dBFS + 6 dB boost.
        let dry = try mpcal(["measure", "--output", "Fake Loop", "--out-channel", "0", "--input", "Fake Loop", "--in-channel", "0",
                             "--level=-20", "--compensate-preamp", "Live", "--dry-run", "--json"]).json()
        let plan = try XCTUnwrap(dry["plan"] as? [String: Any])
        XCTAssertEqual(try XCTUnwrap(plan["levelDBFS"] as? Double), -14, accuracy: 1e-9)
        XCTAssertEqual((plan["preampCompensation"] as? [String: Any])?["sweepBoostDB"] as? Double, 6)
        // Capped at −6 dBFS: −10 + 6 → −6 (boost 4) with a warning.
        let capped = mpcal(["measure", "--output", "Fake Loop", "--out-channel", "0", "--input", "Fake Loop", "--in-channel", "0",
                            "--level=-10", "--compensate-preamp", "Live", "--dry-run", "--json"])
        XCTAssertTrue(capped.err.contains("capped"), capped.err)
        let cplan = try XCTUnwrap(try capped.json()["plan"] as? [String: Any])
        XCTAssertEqual(try XCTUnwrap(cplan["levelDBFS"] as? Double), -6, accuracy: 1e-9)
        XCTAssertEqual(MeasureCommand.compensated(level: -10, preampDB: -6, profile: "x").1.sweepBoostDB ?? 0, 4, accuracy: 1e-12)
        XCTAssertEqual(MeasureCommand.compensated(level: -30, preampDB: 2, profile: "x").level, -30, "positive preamp: no boost")

        // Real (fake-audio) run: the "live" chain attenuates by 6 dB; compensation restores the level.
        audio.process = { s in s.map { $0 * Float(pow(10, -6.0 / 20)) } }
        let save = path("comp.json")
        XCTAssertEqual(mpcal(["measure", "--output", "Fake Loop", "--out-channel", "0", "--input", "Fake Loop", "--in-channel", "0",
                              "--level=-20", "--duration", "1", "--compensate-preamp", "Live", "--save", save]).code, 0)
        let doc = try MeasurementDocument.load(save)
        XCTAssertEqual(doc.sweep?.amplitudeDBFS ?? 0, -14, accuracy: 1e-9)
        XCTAssertEqual(doc.preampCompensation?.responseOffsetDB, 6)
        XCTAssertEqual(try XCTUnwrap(doc.response.magnitude(at: 1000)), 0, accuracy: 0.2)
    }

    // MARK: profile delete / export

    func testProfileDeleteMovesToTrashByDefault() throws {
        let p = try saveProfile(name: "Gone", preampDB: 0)
        let file = ProfileStore(directory: store).url(for: p.id)
        try ProfileStore(directory: store).updateAssignments { $0.defaultProfileID = p.id }
        let r = mpcal(["profile", "delete", "Gone"])
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertTrue(r.out.contains("in the Trash"), r.out)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.appendingPathComponent("TestTrash/\(p.id.uuidString).json").path))
        XCTAssertNil(ProfileStore(directory: store).loadAssignments().table.defaultProfileID)
    }

    func testREWExportWritesOneFilePerChannel() throws {
        var p = Profile(name: "Stereo")
        p.stereoEQ = StereoEQ(left: EQSettings(preampDB: -2, filters: [PEQFilter(kind: .peaking, frequency: 100, gainDB: -3, q: 1)]),
                              right: EQSettings(preampDB: -1, filters: [PEQFilter(kind: .peaking, frequency: 200, gainDB: -2, q: 1)]))
        _ = try ProfileStore(directory: store).save(p)
        let out = path("stereo.txt")
        let r = mpcal(["profile", "export", "Stereo", "--format", "rew", "--out", out])
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path("stereo-L.txt")))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path("stereo-R.txt")))
        XCTAssertTrue(try String(contentsOfFile: path("stereo-R.txt"), encoding: .utf8).contains("200"))
    }
}

/// Small synthetic helpers for these tests.
enum Synth {
    static func noise(count: Int, sigma: Double, seed: UInt64 = 99) -> [Float] {
        var s = seed
        func u() -> Double {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return (Double(s >> 11) + 0.5) / Double(1 << 53)
        }
        return (0..<count).map { _ in Float(sigma * sqrt(-2 * log(u())) * cos(2 * .pi * u())) }
    }

    static func noisySweepRecording() -> (recording: [Float], sweep: LogSweep) {
        let sweep = LogSweep(config: SweepConfig(duration: 1, amplitudeDBFS: -20, leadingSilence: 0.3, trailingSilence: 0.5))
        let n = noise(count: sweep.playback.count, sigma: 3e-3)
        return (zip(sweep.playback, n).map { $0 + $1 + 2e-3 }, sweep)
    }
}

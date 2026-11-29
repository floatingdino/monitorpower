import Foundation
import MPCore
import MPFit
import MPProfile
import XCTest
@testable import mpcal

/// T23: multi-channel measure, left/right fit, verify usable-range clamp, help text, mic-cal invert,
/// AutoEq refit. Fake devices/audio/transport only.
final class T23CommandTests: MPCalTestCase {
    // MARK: Multi-channel playback

    func testOutChannelListAndRepeatDriveSeveralChannels() throws {
        let save = path("m.json")
        let r = mpcal(["measure", "--output", "Fake Loop", "--out-channel", "0,1", "--input", "Fake Loop", "--in-channel", "1",
                       "--loopback-channel", "0", "--level=-30", "--duration", "1", "--save", save])
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertEqual(audio.calls.last?.configuration.outputChannels, [0, 1])
        XCTAssertTrue(r.out.contains("output channels 0, 1 (same sweep on each)"), r.out)
        let doc = try MeasurementDocument.load(save)
        XCTAssertEqual(doc.capture?.outputChannel, 0)
        XCTAssertEqual(doc.capture?.outputChannels, [0, 1])
        XCTAssertEqual(doc.acousticDelaySamples, 0, "loopback reference works with several driven channels")

        XCTAssertEqual(mpcal(["measure", "--output", "Fake Loop", "--out-channel", "2", "--out-channel", "0", "--input", "Fake Loop",
                              "--in-channel", "1", "--level=-30", "--duration", "0.5"]).code, 0)
        XCTAssertEqual(audio.calls.last?.configuration.outputChannels, [0, 2])
    }

    func testMultiChannelDryRunJSONAndValidation() throws {
        let r = mpcal(["measure", "--output", "Fake Loop", "--out-channel", "1,3", "--input", "Fake Loop", "--in-channel", "0",
                       "--level=-40", "--dry-run", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        let plan = try XCTUnwrap(try r.json()["plan"] as? [String: Any])
        XCTAssertEqual(plan["outputChannels"] as? [Int], [1, 3])
        XCTAssertEqual(plan["outputChannel"] as? Int, 1)
        XCTAssertTrue(audio.calls.isEmpty)
        XCTAssertEqual(mpcal(["measure", "--output", "Fake Loop", "--out-channel", "0,9", "--input", "Fake Loop", "--in-channel", "0",
                              "--level=-40", "--dry-run"]).code, MPCalExit.usage, "channel 9 doesn't exist")
        XCTAssertEqual(mpcal(["measure", "--output", "Fake Loop", "--out-channel", "0,x", "--input", "Fake Loop", "--in-channel", "0",
                              "--level=-40"]).code, MPCalExit.usage)
        XCTAssertEqual(mpcal(["measure", "--output", "Fake Loop", "--input", "Fake Loop", "--in-channel", "0",
                              "--level=-40"]).code, MPCalExit.usage, "--out-channel is required")
        // Physical outputs are still refused with several channels.
        XCTAssertEqual(mpcal(["measure", "--output", "Fake Speakers USB", "--out-channel", "0,1", "--input", "Fake Speakers USB",
                              "--in-channel", "1", "--level=-40"]).code, MPCalExit.safetyRefusal)
        XCTAssertTrue(audio.calls.isEmpty)
    }

    func testNonFiniteLevelStaysAUsageError() {
        XCTAssertEqual(mpcal(["measure", "--output", "Fake Loop", "--out-channel", "0", "--input", "Fake Loop", "--in-channel", "0",
                              "--level=nan"]).code, MPCalExit.usage)
    }

    // MARK: Mic-cal invert

    func testMicCalInvertAddsTheFileValues() throws {
        let cal = path("cal.txt")
        try "*1000Hz\t-39.3\n20 0\n1000 0\n5000 3\n20000 3\n".write(toFile: cal, atomically: true, encoding: .utf8)
        let save = path("m.json")
        let r = mpcal(["measure", "--output", "Fake Loop", "--out-channel", "0", "--input", "Fake Loop", "--in-channel", "1",
                       "--level=-30", "--duration", "1", "--mic-cal", cal, "--mic-cal-invert", "--save", save])
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertTrue(r.out.contains("inverted"), r.out)
        let doc = try MeasurementDocument.load(save)
        XCTAssertEqual(doc.micCalibration?.inverted, true)
        XCTAssertEqual(try XCTUnwrap(doc.response.magnitude(at: 10_000)), 3, accuracy: 0.2, "correction file is added")
    }

    // MARK: Left/right fit

    private func writeSpeaker(_ name: String, _ filters: [PEQFilter], offset: Double) throws -> String {
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 48)
        let r = FilterCascade.response(filters: filters, frequencies: grid, sampleRate: 48_000)
        let doc = MeasurementDocument(source: "synthetic", label: name,
                                      response: FrequencyResponse(frequencies: grid, magnitudeDB: r.magnitudeDB.map { $0 + offset - 20 }))
        let p = path(name + ".json")
        try doc.write(to: URL(fileURLWithPath: p))
        return p
    }

    func testFitLeftRightSavesPerChannelProfileAndExportRoundTrips() throws {
        let l = try writeSpeaker("left", [PEQFilter(kind: .peaking, frequency: 150, gainDB: 6, q: 3)], offset: 2)
        let rr = try writeSpeaker("right", [PEQFilter(kind: .peaking, frequency: 8000, gainDB: 5, q: 2)], offset: 0)
        let apo = path("lr.txt")
        let r = mpcal(["fit", "--measurement-left", l, "--measurement-right", rr, "--target", "flat", "--preset", "generic",
                       "--fmin", "40", "--fmax", "16000", "--save-profile", "--name", "Desk LR", "--export", "eqapo:\(apo)", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        let st = try XCTUnwrap(try r.json()["stereo"] as? [String: Any])
        XCTAssertEqual(st["mode"] as? String, "separate")
        XCTAssertEqual(try XCTUnwrap(st["measuredLevelDifferenceDB"] as? Double), 2, accuracy: 0.3)
        let left = try XCTUnwrap(st["left"] as? [String: Any]), right = try XCTUnwrap(st["right"] as? [String: Any])
        XCTAssertGreaterThan(try XCTUnwrap(left["levelTrimDB"] as? Double), 1)
        XCTAssertEqual(right["levelTrimDB"] as? Double, 0)

        let store = ProfileStore(directory: self.store, trash: MPCalEnvironment.trash)
        let p = try XCTUnwrap(store.loadAll().profiles.first { $0.name == "Desk LR" })
        XCTAssertFalse(p.isStereoLinked)
        XCTAssertEqual(p.measurements.map(\.channel), [.left, .right])
        XCTAssertTrue(p.eq(for: .left).filters.contains { abs($0.frequency - 150) < 30 && $0.gainDB < -3 })
        XCTAssertTrue(p.eq(for: .right).filters.contains { abs($0.frequency - 8000) < 1600 && $0.gainDB < -3 })
        XCTAssertLessThan(p.eq(for: .left).preampDB, p.eq(for: .right).preampDB, "louder left channel is trimmed")

        // Equalizer APO export with Channel: sections round-trips through profile import.
        let text = try String(contentsOfFile: apo, encoding: .utf8)
        XCTAssertTrue(text.contains("Channel: L") && text.contains("Channel: R"), text)
        let imp = mpcal(["profile", "import", apo, "--format", "eqapo", "--name", "Back"])
        XCTAssertEqual(imp.code, 0, imp.err)
        let back = try XCTUnwrap(store.loadAll().profiles.first { $0.name == "Back" })
        for ch in AudioChannel.allCases {
            XCTAssertEqual(back.eq(for: ch).preampDB, p.eq(for: ch).preampDB, accuracy: 0.005)
            XCTAssertEqual(back.eq(for: ch).filters.count, p.eq(for: ch).filters.count)
            let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 12)
            let a = back.response(on: grid, channel: ch), b = p.response(on: grid, channel: ch)
            XCTAssertLessThan(zip(a.magnitudeDB, b.magnitudeDB).map { abs($0 - $1) }.max()!, 0.02)
        }
    }

    func testFitLinkedAndValidation() throws {
        let l = try writeSpeaker("l2", [PEQFilter(kind: .peaking, frequency: 200, gainDB: 6, q: 3)], offset: 0)
        let rr = try writeSpeaker("r2", [PEQFilter(kind: .peaking, frequency: 200, gainDB: 4, q: 3)], offset: 0)
        let r = mpcal(["fit", "--measurement-left", l, "--measurement-right", rr, "--target", "flat", "--preset", "generic",
                       "--link", "--save-profile", "--name", "Linked"])
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertTrue(r.out.contains("one linked correction"), r.out)
        XCTAssertTrue(r.out.contains("Level L − R"), r.out)
        let p = try XCTUnwrap(ProfileStore(directory: store, trash: MPCalEnvironment.trash).loadAll().profiles.first { $0.name == "Linked" })
        XCTAssertEqual(p.eq(for: .left).filters, p.eq(for: .right).filters)

        XCTAssertEqual(mpcal(["fit", "--measurement-left", l, "--target", "flat"]).code, MPCalExit.usage)
        XCTAssertEqual(mpcal(["fit", "--measurement", l, "--measurement-left", l, "--measurement-right", rr, "--target", "flat"]).code,
                       MPCalExit.usage)
        XCTAssertEqual(mpcal(["fit", "--measurement", l, "--target", "flat", "--link"]).code, MPCalExit.usage)
        XCTAssertEqual(mpcal(["fit", "--target", "flat"]).code, MPCalExit.usage)
    }

    // MARK: Verify usable-range clamp

    private func writeWithUsableRange(_ name: String, low: Double, high: Double) throws -> String {
        // Flat except a big bump at 40 Hz, below the usable range.
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 24)
        var doc = MeasurementDocument(source: "synthetic", response: FrequencyResponse(
            frequencies: grid, magnitudeDB: grid.map { abs(log2($0 / 40)) < 0.4 ? 12 : 0 }))
        let q = "{\"verdict\":\"warn\",\"issues\":[],\"clippedSampleCount\":0,\"peakDBFS\":-20,\"rmsDBFS\":-30,\"bandSNR\":[],"
            + "\"usableRange\":{\"low\":\(low),\"high\":\(high)}}"
        doc.quality = try CalJSON.decoder().decode(QualitySummary.self, from: Data(q.utf8))
        let p = path(name)
        try doc.write(to: URL(fileURLWithPath: p))
        return p
    }

    func testVerifyClampsToUsableRangeAndMarksBandsNotAssessed() throws {
        let m = try writeWithUsableRange("v.json", low: 90, high: 18_000)
        let r = mpcal(["verify", "--measurement", m, "--target", "flat"])
        XCTAssertEqual(r.code, 0, r.out + r.err)
        XCTAssertTrue(r.out.contains("Checked band clamped to the measurement's usable range"), r.out)
        XCTAssertTrue(r.out.contains("not assessed"), r.out)

        let j = mpcal(["verify", "--measurement", m, "--target", "flat", "--json"])
        let obj = try j.json()
        XCTAssertEqual(obj["pass"] as? Bool, true)
        XCTAssertEqual(try XCTUnwrap(obj["bandMin"] as? Double), 90, accuracy: 1e-9)
        let bands = try XCTUnwrap(obj["bands"] as? [[String: Any]])
        let b31 = try XCTUnwrap(bands.first { ($0["centerFrequency"] as? Double).map { abs($0 - 31.25) < 0.1 } == true })
        XCTAssertEqual(b31["status"] as? String, "not-assessed")
        XCTAssertEqual(b31["assessed"] as? Bool, false)
        XCTAssertNotNil(obj["usableRangeClamp"])
        XCTAssertFalse((obj["notAssessedBands"] as? [Double] ?? []).isEmpty)

        let all = mpcal(["verify", "--measurement", m, "--target", "flat", "--ignore-usable-range"])
        XCTAssertEqual(all.code, MPCalExit.verificationFailed, "the 40 Hz bump fails once the full band is judged")
        XCTAssertTrue(all.err.contains("although only"), all.err)
        // An explicit band is still intersected with the usable range.
        let band = mpcal(["verify", "--measurement", m, "--target", "flat", "--band", "20:1000", "--json"])
        XCTAssertEqual(band.code, 0)
        XCTAssertEqual(try XCTUnwrap(try band.json()["bandMin"] as? Double), 90, accuracy: 1e-9)
    }

    func testVerifyRefusesWhenBandIsOutsideUsableRange() throws {
        let m = try writeWithUsableRange("v2.json", low: 2000, high: 18_000)
        let r = mpcal(["verify", "--measurement", m, "--target", "flat", "--band", "20:500"])
        XCTAssertEqual(r.code, MPCalExit.failure)
        XCTAssertTrue(r.err.contains("--ignore-usable-range"), r.err)
    }

    // MARK: Help text

    func testHelpHasNoRawSwiftDescriptions() {
        let commands: [[String]] = [
            [], ["devices"], ["targets"], ["targets", "list"], ["targets", "show"], ["targets", "import"], ["measure"], ["analyze"],
            ["average"], ["fit"], ["verify"], ["profile"], ["profile", "list"], ["profile", "show"], ["profile", "delete"],
            ["profile", "rename"], ["profile", "duplicate"], ["profile", "import"], ["profile", "export"], ["profile", "assign"],
            ["profile", "unassign"], ["profile", "bypass"], ["profile", "resolve"], ["profile", "default"],
            ["profile", "autoeq"], ["profile", "autoeq", "search"], ["profile", "autoeq", "import"],
        ]
        for c in commands {
            let r = mpcal(c + ["--help"])
            XCTAssertEqual(r.code, 0, "\(c)")
            for bad in ["SmoothingArgument", "FrequencyBand(", "ChannelList(", "Optional(", "(value:", "MPFit.", "MPProfile.", "ExportSpec("] {
                XCTAssertFalse(r.out.contains(bad), "\(c) help contains \(bad):\n\(r.out)")
            }
        }
        let v = mpcal(["verify", "--help"]).out
        XCTAssertTrue(v.contains("default: 6 (1/6 octave)"), v)
        XCTAssertTrue(v.contains("--ignore-usable-range"))
        let f = mpcal(["fit", "--help"]).out
        XCTAssertTrue(f.contains("--measurement-left") && f.contains("--link") && f.contains("default: 300:3k"), f)
        let m = mpcal(["measure", "--help"]).out
        XCTAssertTrue(m.contains("--mic-cal-invert") && m.contains("<n[,n…]>"), m)
    }

    // MARK: AutoEq refit

    static let csv = """
    frequency,raw,smoothed,error,error_smoothed,equalization,parametric_eq,fixed_band_eq,equalized_raw,equalized_smoothed,target
    20.00,-6.00,-6.10,-9.00,-9.10,6.00,5.50,3.00,0.00,-0.10,3.00
    100.00,-2.00,-2.00,-5.00,-5.00,5.00,4.00,2.00,3.00,3.00,3.00
    1000.00,0.00,0.00,0.00,0.00,0.00,0.20,0.00,0.00,0.00,0.00
    3000.00,6.00,6.00,6.00,6.00,-6.00,-5.00,-4.00,-2.00,-2.10,-2.00
    10000.00,4.00,3.90,6.00,5.90,-6.00,-5.00,-4.00,-2.00,-2.10,-2.00
    20000.00,-8.00,-8.00,-2.00,-2.00,2.00,1.50,0.00,-6.00,-6.00,-6.00
    """

    private func installTransport(csv: String?) -> FakeAutoEqTransport {
        let t = FakeAutoEqTransport()
        t.csvText = csv
        MPCalEnvironment.autoEqTransportFactory = { t }
        return t
    }

    func testAutoEqImportRefitToTarget() throws {
        _ = installTransport(csv: Self.csv)
        let r = mpcal(["profile", "autoeq", "import", "Acme Studio 100", "--source", "oratory1990", "--cache", path("c"),
                       "--refit-target", "flat", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        let obj = try r.json()
        let refit = try XCTUnwrap(obj["refit"] as? [String: Any])
        XCTAssertEqual(refit["target"] as? String, "flat")
        let p = try XCTUnwrap(ProfileStore(directory: store, trash: MPCalEnvironment.trash).loadAll().profiles.first)
        XCTAssertEqual(p.targetID, "flat")
        XCTAssertEqual(p.source, .importedAutoEq)
        XCTAssertEqual(p.attribution?.source, "oratory1990", "attribution kept")
        XCTAssertTrue(p.notes.contains("Refitted by MonitorPower"))
        XCTAssertNotEqual(p.filters.map(\.frequency), [105, 2500, 10_000], "not AutoEq's own filters")
        XCTAssertTrue(p.filters.contains { $0.frequency > 1500 && $0.frequency < 6000 && $0.gainDB < -2 }, "\(p.filters)")
        XCTAssertNotNil(p.measurements.first?.predictedCorrected)
    }

    func testAutoEqRefitNeedsTheRawCurve() throws {
        let t = installTransport(csv: nil)
        let r = mpcal(["profile", "autoeq", "import", "Acme Studio 100", "--cache", path("c"), "--refit-target", "headphone.harman-oe-2018"])
        XCTAssertEqual(r.code, MPCalExit.failure)
        XCTAssertTrue(r.err.contains("raw measurement"), r.err)
        XCTAssertTrue(ProfileStore(directory: store, trash: MPCalEnvironment.trash).loadAll().profiles.isEmpty)
        // An unknown target fails before any download.
        let before = t.requests.count
        XCTAssertEqual(mpcal(["profile", "autoeq", "import", "Acme Studio 100", "--cache", path("c2"), "--refit-target", "nope"]).code,
                       MPCalExit.failure)
        XCTAssertEqual(t.requests.count, before)
    }
}

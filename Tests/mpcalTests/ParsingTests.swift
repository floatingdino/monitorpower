import ArgumentParser
import MPFit
import XCTest
@testable import mpcal

/// Argument parsing and validation for each command (no execution).
final class ParsingTests: XCTestCase {
    private func parse<T: ParsableCommand>(_ args: [String], as: T.Type, file: StaticString = #filePath,
                                           line: UInt = #line) throws -> T {
        let c = try MPCal.parseAsRoot(args)
        return try XCTUnwrap(c as? T, "parsed \(type(of: c))", file: file, line: line)
    }

    private func assertRejected(_ args: [String], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try MPCal.parseAsRoot(args), "\(args) should be rejected", file: file, line: line)
    }

    func testDevices() throws {
        let d = try parse(["devices", "--outputs", "--json"], as: DevicesCommand.self)
        XCTAssertTrue(d.outputs); XCTAssertFalse(d.inputs); XCTAssertTrue(d.global.json)
        assertRejected(["devices", "--inputs", "--outputs"])
        assertRejected(["devices", "--bogus"])
    }

    func testTargets() throws {
        XCTAssertNotNil(try parse(["targets"], as: TargetsCommand.List.self))
        let s = try parse(["targets", "show", "flat"], as: TargetsCommand.Show.self)
        XCTAssertEqual(s.id, "flat")
        let i = try parse(["targets", "import", "t.csv", "--id", "my.t", "--name", "Mine", "--category", "room"],
                          as: TargetsCommand.Import.self)
        XCTAssertEqual(i.id, "my.t"); XCTAssertEqual(i.category, "room")
        assertRejected(["targets", "import", "t.csv", "--category", "bogus"])
        assertRejected(["targets", "show"])
    }

    func testMeasureParsesNegativeLevelBothWays() throws {
        let base = ["measure", "--output", "Wing", "--out-channel", "0", "--input", "Wing", "--in-channel", "1"]
        let a = try parse(base + ["--level", "-40"], as: MeasureCommand.self)
        XCTAssertEqual(a.level, -40); XCTAssertEqual(a.inChannel, 1); XCTAssertFalse(a.allowPhysicalOutput)
        let b = try parse(base + ["--level=-12.5", "--repeats", "3", "--loopback-channel", "0", "--duration", "5"],
                          as: MeasureCommand.self)
        XCTAssertEqual(b.level, -12.5); XCTAssertEqual(b.sweep.repeats, 3); XCTAssertEqual(b.loopbackChannel, 0)
        XCTAssertEqual(b.sweep.duration, 5)
        // Defaults when not given.
        XCTAssertEqual(a.sweep.start, 20); XCTAssertEqual(a.sweep.end, 22_000); XCTAssertEqual(a.sweep.duration, 3)
        assertRejected(base + ["--level", "-40", "--loopback-channel", "1"])  // same as in-channel
        assertRejected(base + ["--level", "-40", "--out-channel", "-1"])
        assertRejected(base + ["--level", "-40", "--repeats", "0"])
        assertRejected(base + ["--level", "-40", "--start", "100", "--end", "50"])
        assertRejected(base + ["--level", "-40", "--duration", "0"])
    }

    func testAnalyze() throws {
        let a = try parse(["analyze", "--recording", "r.wav", "--channel", "1", "--loopback-channel", "0"], as: AnalyzeCommand.self)
        XCTAssertEqual(a.channel, 1); XCTAssertEqual(a.level, -12); XCTAssertEqual(a.sweep.duration, 3)
        XCTAssertEqual(a.sweep.lead, 0.5); XCTAssertEqual(a.sweep.tail, 1)
        let b = try parse(["analyze", "--recording", "r.wav", "--level", "-30"], as: AnalyzeCommand.self)
        XCTAssertEqual(b.level, -30)
        assertRejected(["analyze"])
        assertRejected(["analyze", "--recording", "r.wav", "--channel", "-1"])
        assertRejected(["analyze", "--recording", "r.wav", "--loopback-channel", "0"])
    }

    func testAverage() throws {
        let a = try parse(["average", "a.json", "b.json", "--save", "c.json", "--method", "vector", "--align", "200:2k"],
                          as: AverageCommand.self)
        XCTAssertEqual(a.measurements, ["a.json", "b.json"]); XCTAssertEqual(a.method, .vector)
        XCTAssertEqual(a.align, FrequencyBand(low: 200, high: 2000))
        assertRejected(["average", "only.json"])
        assertRejected(["average", "a.json", "b.json", "--method", "median"])
        assertRejected(["average", "a.json", "b.json", "--align", "2000:200"])
    }

    func testFit() throws {
        let f = try parse(["fit", "--measurement", "m.json", "--target", "flat", "--preset", "headphone", "--max-filters", "5",
                           "--max-boost", "4", "--fmin", "30", "--fmax", "15000", "--smoothing", "variable",
                           "--export", "eqapo:a.txt", "--export", "fir-wav:b.wav", "--save-profile", "--kind", "headphones"],
                          as: FitCommand.self)
        XCTAssertEqual(f.preset, .headphone); XCTAssertEqual(f.maxFilters, 5)
        XCTAssertEqual(f.export, [ExportSpec(format: .eqapo, path: "a.txt"), ExportSpec(format: .firWav, path: "b.wav")])
        XCTAssertEqual(f.smoothing?.value, .variable); XCTAssertEqual(f.kind, .headphones)
        let cfg = f.fitConfig(preset: .headphone)
        XCTAssertEqual(cfg.maxFilters, 5); XCTAssertEqual(cfg.maxBoostDB, 4); XCTAssertEqual(cfg.fmin, 30)
        XCTAssertEqual(cfg.fmax, 15_000); XCTAssertEqual(cfg.smoothing, .variable)
        let noTransition = try parse(["fit", "--measurement", "m", "--target", "flat", "--transition", "none"], as: FitCommand.self)
        XCTAssertNil(noTransition.fitConfig(preset: .room).transition)
        let t = try parse(["fit", "--measurement", "m", "--target", "flat", "--transition", "250"], as: FitCommand.self)
        XCTAssertEqual(t.fitConfig(preset: .room).transition?.frequency, 250)
        // T77: --tilt adds the tilt kind to any preset, --no-tilt removes it, neither leaves the preset alone.
        let tilt = try parse(["fit", "--measurement", "m", "--target", "flat", "--tilt"], as: FitCommand.self)
        XCTAssertEqual(tilt.fitConfig(preset: .headphone).allowedKinds, [.peaking, .lowShelf, .highShelf, .tilt])
        let noTilt = try parse(["fit", "--measurement", "m", "--target", "flat", "--no-tilt"], as: FitCommand.self)
        XCTAssertFalse(noTilt.fitConfig(preset: .room).allowedKinds.contains(.tilt))
        XCTAssertEqual(t.fitConfig(preset: .room).allowedKinds, FitConfig.room.allowedKinds)
        for bad in [["--max-filters", "0"], ["--export", "pdf:x"], ["--export", "eqapo:"], ["--fmin", "100", "--fmax", "50"],
                    ["--smoothing", "abc"], ["--transition", "-3"], ["--kind", "car"], ["--max-cut", "-1"]] {
            assertRejected(["fit", "--measurement", "m", "--target", "flat"] + bad)
        }
        assertRejected(["fit", "--target", "flat"])
    }

    func testProfile() throws {
        XCTAssertNotNil(try parse(["profile"], as: ProfileCommand.List.self))
        let e = try parse(["profile", "export", "Desk", "--format", "camilladsp", "--out", "x.yml"], as: ProfileCommand.Export.self)
        XCTAssertEqual(e.format, .camilladsp)
        let i = try parse(["profile", "import", "x.txt", "--format", "rew", "--name", "N", "--kind", "speakers"],
                          as: ProfileCommand.Import.self)
        XCTAssertEqual(i.format, .rew); XCTAssertEqual(i.kind, .speakers)
        let a = try parse(["profile", "assign", "Desk", "--match-uid", "U", "--data-source", "Headphones"], as: ProfileCommand.Assign.self)
        XCTAssertEqual(a.selector.matchUid, "U"); XCTAssertEqual(a.selector.dataSource, "Headphones")
        let b = try parse(["profile", "bypass", "on"], as: ProfileCommand.Bypass.self)
        XCTAssertEqual(b.state, .on); XCTAssertTrue(b.selector.isEmpty)
        XCTAssertNotNil(try parse(["profile", "rename", "A", "B"], as: ProfileCommand.Rename.self))
        XCTAssertNotNil(try parse(["profile", "default", "none"], as: ProfileCommand.Default.self))
        assertRejected(["profile", "export", "Desk", "--format", "pdf", "--out", "x"])
        assertRejected(["profile", "export", "Desk", "--format", "eqapo"])
        assertRejected(["profile", "import", "x", "--format", "foo"])
        assertRejected(["profile", "assign", "Desk", "--match-uid", "U", "--match-name", "N"])
        assertRejected(["profile", "bypass", "maybe"])
        assertRejected(["profile", "rename", "A", " "])
    }

    func testVerify() throws {
        let v = try parse(["verify", "--measurement", "m", "--target", "flat", "--band", "100:10k", "--tolerance", "2",
                           "--profile", "Desk", "--channel", "right"], as: VerifyCommand.self)
        XCTAssertEqual(v.band, FrequencyBand(low: 100, high: 10_000)); XCTAssertEqual(v.tolerance, 2)
        XCTAssertEqual(v.channel, .right); XCTAssertEqual(v.smoothing.value, .fractionalOctave(6))
        assertRejected(["verify", "--measurement", "m", "--target", "flat", "--tolerance", "0"])
        assertRejected(["verify", "--measurement", "m", "--target", "flat", "--band", "100"])
        assertRejected(["verify", "--measurement", "m", "--target", "flat", "--band", "0:100"])
        assertRejected(["verify", "--measurement", "m"])
    }

    func testFrequencyBandParsing() {
        XCTAssertEqual(FrequencyBand(argument: "20:20k"), FrequencyBand(low: 20, high: 20_000))
        XCTAssertEqual(FrequencyBand(argument: "1.5k:16K"), FrequencyBand(low: 1500, high: 16_000))
        XCTAssertNil(FrequencyBand(argument: "20-20k"))
        XCTAssertNil(FrequencyBand(argument: "a:b"))
    }
}

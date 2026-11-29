import Foundation
import MPAudio
import MPCore
import MPCurves
import MPMeasure
import MPSim
import XCTest
@testable import mpcal

/// Fake play+record that gives every input channel its own simulated microphone (no audio I/O).
final class PerChannelFakeAudio: AudioRunner {
    var systems: [Int: SimulatedSystem]
    var calls: [PlayRecordSession.Configuration] = []
    init(_ systems: [Int: SimulatedSystem]) { self.systems = systems }

    func playRecord(_ c: PlayRecordSession.Configuration, signal: [Float]) throws -> CapturedAudio {
        calls.append(c)
        let length = signal.count + Int(c.tailSeconds * c.sampleRate)
        let channels: [[Float]] = c.inputChannels.map { ch in
            var rec = (systems[ch] ?? SimulatedSystem()).process(signal, sampleRate: c.sampleRate)
            if rec.count < length { rec += [Float](repeating: 0, count: length - rec.count) }
            return Array(rec.prefix(length))
        }
        return CapturedAudio(recording: channels, sampleRate: c.sampleRate, appliedGainDB: 0, reportedRoundTripFrames: 0,
                             usedPrivateAggregate: false, overloadCount: 0, discontinuityCount: 0)
    }
}

/// T26: `mpcal miccal derive|measure`. Fake devices/audio only.
final class T26MicCalCommandTests: MPCalTestCase {
    let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 48)

    func curve(_ filters: [PEQFilter], offset: Double = 0) -> FrequencyResponse {
        let r = FilterCascade.response(filters: filters, frequencies: grid, sampleRate: 192_000)
        return FrequencyResponse(frequencies: grid, magnitudeDB: r.magnitudeDB.map { $0 + offset })
    }

    lazy var source = curve([PEQFilter(kind: .highPass, frequency: 50, gainDB: 0, q: 0.7),
                             PEQFilter(kind: .peaking, frequency: 2_000, gainDB: -3, q: 2)], offset: -25)
    lazy var dutMic = curve([PEQFilter(kind: .lowShelf, frequency: 60, gainDB: -4, q: 0.7),
                             PEQFilter(kind: .peaking, frequency: 7_500, gainDB: 3, q: 1.2)])
    lazy var refMic = curve([PEQFilter(kind: .peaking, frequency: 10_000, gainDB: 2, q: 2)])

    func quality(usable: ClosedRange<Double>?, snr: [Double: Double]) -> QualitySummary {
        let bands = snr.keys.sorted().map { BandSNR(centerFrequency: $0, snrDB: snr[$0]!, effectiveSNRDB: snr[$0]!, noiseDBFS: -90,
                                                     sweepScaleForTarget: 1) }
        return QualitySummary(QualityReport(verdict: .pass, issues: [], clippedSampleCount: 0, peakDBFS: -20, rmsDBFS: -25,
                                            bandSNR: bands, usableRange: usable))
    }

    @discardableResult
    func writeDoc(_ name: String, _ response: FrequencyResponse, quality: QualitySummary? = nil,
                  calibratedWith cal: FrequencyResponse? = nil) throws -> String {
        var doc = MeasurementDocument(source: "synthetic", label: name, response: response)
        doc.quality = quality
        if let cal {
            doc.uncalibratedResponse = response
            doc.response = MicCalibration(response: cal).apply(to: response)
            doc.micCalibration = MicCalSummary(path: "ref.txt", cal: MicCalibration(response: cal))
        }
        let p = path(name + ".json")
        try doc.write(to: URL(fileURLWithPath: p))
        return p
    }

    func writeRefCal() throws -> String {
        let p = path("ref-cal.txt")
        try MicCalibration(response: refMic, sensitivityDB: -38, sensitivityFrequencyHz: 1000).fileText()
            .write(toFile: p, atomically: true, encoding: .utf8)
        return p
    }

    func expected(_ f: Double) -> Double { dutMic.magnitude(at: f)! - dutMic.magnitude(at: 1000)! }

    // MARK: derive

    func testDeriveSubstitutionWritesARoundTrippingCalFile() throws {
        let allGood = [31.5: 50.0, 63: 50, 125: 50, 250: 50, 500: 50, 1000: 50, 2000: 50, 4000: 50, 8000: 50, 16000: 30]
        let dut = try writeDoc("dut", source + dutMic + 3, quality: quality(usable: 25...19_000, snr: allGood))
        let ref = try writeDoc("ref", source + refMic, quality: quality(usable: 20...20_000, snr: allGood))
        let out = path("dut-cal.txt")
        let r = mpcal(["miccal", "derive", "--method", "substitution", "--dut", dut, "--reference", ref,
                       "--reference-cal", try writeRefCal(), "--smoothing", "none", "--serial", "123-4567", "--label", "desk test",
                       "--save", out])
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertTrue(r.out.contains("Trustworthy range: 25.2–18.8k Hz"), r.out)
        XCTAssertTrue(r.out.contains("Saved REW-style calibration"), r.out)
        let cal = try MicCalibration.load(contentsOf: URL(fileURLWithPath: out))
        XCTAssertEqual(cal.format, .dayton)
        XCTAssertEqual(cal.serialNumber, "123-4567")
        XCTAssertEqual(cal.sensitivityFrequencyHz, 1000)
        XCTAssertEqual(cal.sensitivityDB!, 3 + dutMic.magnitude(at: 1000)!, accuracy: 0.01)
        for f in [30.0, 100, 1000, 7500, 15_000] { XCTAssertEqual(cal.deviation(at: f), expected(f), accuracy: 0.03, "\(f)") }
        XCTAssertEqual(cal.deviation(at: 20), cal.deviation(at: 25), accuracy: 0.01, "held below the usable range")
        let text = try String(contentsOfFile: out, encoding: .utf8)
        XCTAssertTrue(text.contains("desk test"))
        XCTAssertTrue(text.contains("mic transfer calibration"))
    }

    func testDeriveJSONReportAndCorrectionAndMiniDSP() throws {
        let dut = try writeDoc("dut", source + dutMic)
        let ref = try writeDoc("ref", source + refMic, calibratedWith: refMic)   // reference already calibrated
        let out = path("c.txt")
        let r = mpcal(["miccal", "derive", "--method", "side-by-side", "--dut", dut, "--reference", ref, "--format", "minidsp",
                       "--write-correction", "--save", out, "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        let j = try r.json()
        XCTAssertEqual(j["method"] as? String, "sideBySide")
        XCTAssertEqual(j["format"] as? String, "miniDSP")
        XCTAssertEqual(j["storesCorrection"] as? Bool, true)
        let range = try XCTUnwrap(j["trustedRange"] as? [String: Double])
        XCTAssertEqual(range["low"]!, 20, accuracy: 0.01)
        let points = try XCTUnwrap(j["points"] as? [[String: Any]])
        XCTAssertGreaterThan(points.count, 200)
        XCTAssertTrue((j["warnings"] as? [[String: Any]])?.contains { $0["code"] as? String == "noQualityData" } ?? false)
        XCTAssertTrue(r.err.contains("using the calibrated response saved in"), r.err)
        let cal = try MicCalibration.load(contentsOf: URL(fileURLWithPath: out))
        XCTAssertEqual(cal.format, .miniDSP)
        XCTAssertEqual(cal.withInversion(true).correction(at: 7500), -expected(7500), accuracy: 0.1,
                       "a correction file loaded with invert corrects like the response file")
    }

    func testDeriveAveragesRepeatsAndWarns() throws {
        let a = try writeDoc("a", source + dutMic)
        let b = try writeDoc("b", source + dutMic + curve([PEQFilter(kind: .peaking, frequency: 3000, gainDB: 3, q: 2)]))
        let known = try writeDoc("known", source)
        let r = mpcal(["miccal", "derive", "--method", "known-response", "--dut", a, "--dut", b, "--reference", known])
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertTrue(r.err.contains("repeats differ"), r.err)
        XCTAssertTrue(r.out.contains("Repeat spread"), r.out)
    }

    func testDeriveLoopbackNeedsNoReferenceAndAcceptsResponseTables() throws {
        let table = path("loop.txt")
        try (["* Freq(Hz) SPL(dB)"] + zip(grid, curve([PEQFilter(kind: .highPass, frequency: 10, gainDB: 0, q: 0.7)]).magnitudeDB)
            .map { String(format: "%.3f %.4f", $0, $1) }).joined(separator: "\n").write(toFile: table, atomically: true, encoding: .utf8)
        let r = mpcal(["miccal", "derive", "--method", "loopback", "--dut", table, "--range", "20:20k"])
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertTrue(r.out.contains("electrical loopback"), r.out)
    }

    func testDeriveUsageAndFailureExitCodes() throws {
        let dut = try writeDoc("dut", source + dutMic)
        let ref = try writeDoc("ref", source + refMic)
        XCTAssertEqual(mpcal(["miccal", "derive", "--method", "substitution", "--reference", ref]).code, MPCalExit.usage, "no --dut")
        XCTAssertEqual(mpcal(["miccal", "derive", "--method", "substitution", "--dut", dut]).code, MPCalExit.usage, "no --reference")
        XCTAssertEqual(mpcal(["miccal", "derive", "--method", "bogus", "--dut", dut]).code, MPCalExit.usage)
        XCTAssertEqual(mpcal(["miccal", "derive", "--method", "loopback", "--dut", dut, "--reference-cal", try writeRefCal()]).code,
                       MPCalExit.usage, "reference cal only for reference mics")
        XCTAssertEqual(mpcal(["miccal", "derive", "--method", "known-response", "--dut", dut, "--reference", ref,
                              "--smoothing", "half"]).code, MPCalExit.usage)
        XCTAssertEqual(mpcal(["miccal", "derive", "--method", "known-response", "--dut", dut, "--reference", ref,
                              "--format", "wav"]).code, MPCalExit.usage)
        XCTAssertEqual(mpcal(["miccal", "derive", "--method", "known-response", "--dut", dut, "--reference", ref,
                              "--reference-cal-invert"]).code, MPCalExit.usage)
        XCTAssertEqual(mpcal(["miccal", "derive", "--method", "known-response", "--dut", path("missing.json"), "--reference", ref]).code,
                       MPCalExit.failure)
        // Nothing trustworthy → failure, no file written.
        let poor = try writeDoc("poor", source + dutMic, quality: quality(usable: nil, snr: [125: 5, 1000: 5, 8000: 5]))
        let out = path("never.txt")
        let r = mpcal(["miccal", "derive", "--method", "known-response", "--dut", poor, "--reference", ref, "--save", out, "--json"])
        XCTAssertEqual(r.code, MPCalExit.failure)
        XCTAssertTrue(r.err.contains("miccal-failed"), r.err)
        XCTAssertFalse(FileManager.default.fileExists(atPath: out))
    }

    func testHelp() {
        let r = mpcal(["miccal", "--help"])
        XCTAssertEqual(r.code, 0)
        XCTAssertTrue(r.out.contains("derive") && r.out.contains("measure"), r.out)
        XCTAssertTrue(mpcal(["miccal", "measure", "--help"]).out.contains("--allow-physical-output"))
        XCTAssertTrue(mpcal(["miccal", "derive", "--help"]).out.contains("USAGE: mpcal miccal derive"))
        XCTAssertTrue(mpcal(["--help"]).out.contains("miccal"))
    }

    // MARK: measure

    var measureBase: [String] {
        ["miccal", "measure", "--output", "Fake Loop", "--out-channel", "0", "--input", "Fake Loop", "--dut-channel", "1"]
    }

    func testMeasureSafetyRules() throws {
        XCTAssertEqual(mpcal(measureBase + ["--method", "loopback"]).code, MPCalExit.usage, "--level is required")
        XCTAssertEqual(mpcal(measureBase + ["--method", "loopback", "--level=-3"]).code, MPCalExit.safetyRefusal)
        XCTAssertEqual(mpcal(measureBase + ["--method", "loopback", "--level=nan"]).code, MPCalExit.usage)
        let phys = ["miccal", "measure", "--method", "loopback", "--output", "Fake Speakers USB", "--out-channel", "0",
                    "--input", "Fake Speakers USB", "--dut-channel", "1", "--level=-30"]
        let r = mpcal(phys)
        XCTAssertEqual(r.code, MPCalExit.safetyRefusal, r.err)
        XCTAssertTrue(r.err.contains("--allow-physical-output"), r.err)
        XCTAssertEqual(mpcal(phys + ["--dry-run"]).code, MPCalExit.safetyRefusal, "refused even for a dry run")
        XCTAssertEqual(mpcal(phys + ["--allow-physical-output", "--dry-run"]).code, 0)
        XCTAssertTrue(audio.calls.isEmpty, "nothing was played")
    }

    func testMeasureValidation() {
        XCTAssertEqual(mpcal(measureBase + ["--method", "substitution", "--level=-30"]).code, MPCalExit.usage)
        XCTAssertEqual(mpcal(measureBase + ["--method", "side-by-side", "--level=-30"]).code, MPCalExit.usage, "needs --reference-channel")
        XCTAssertEqual(mpcal(measureBase + ["--method", "side-by-side", "--reference-channel", "1", "--level=-30"]).code, MPCalExit.usage)
        XCTAssertEqual(mpcal(measureBase + ["--method", "known-response", "--level=-30"]).code, MPCalExit.usage, "needs --known")
        XCTAssertEqual(mpcal(measureBase + ["--method", "loopback", "--reference-cal", "x.txt", "--level=-30"]).code, MPCalExit.usage)
        XCTAssertEqual(mpcal(measureBase + ["--method", "side-by-side", "--reference-channel", "9", "--level=-30", "--dry-run"]).code,
                       MPCalExit.usage, "channel 9 doesn't exist on Fake Loop")
        XCTAssertEqual(mpcal(measureBase + ["--method", "loopback", "--level=-30", "--end", "30000"]).code, MPCalExit.usage, "above Nyquist")
        XCTAssertTrue(audio.calls.isEmpty)
    }

    func testMeasureDryRunPlansWithoutPlaying() throws {
        let r = mpcal(measureBase + ["--method", "side-by-side", "--reference-channel", "0", "--level=-30", "--dry-run", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        let plan = try XCTUnwrap(try r.json()["plan"] as? [String: Any])
        XCTAssertEqual(plan["dutChannel"] as? Int, 1)
        XCTAssertEqual(plan["referenceChannel"] as? Int, 0)
        XCTAssertTrue(r.err.contains("About to play"), r.err)
        XCTAssertTrue(audio.calls.isEmpty)
    }

    func testMeasureSideBySideRecoversTheDUTFromTwoSimulatedMics() throws {
        let refColour = refMic, dutColour = SimScenario.colouredMicResponse
        let speaker = SimScenario.bookshelfSpeaker
        func sys(_ c: FrequencyResponse) -> SimulatedSystem {
            SimulatedSystem(loudspeaker: speaker, microphone: Microphone(colouration: c),
                            interface: AudioInterface(latencySamples: 200, noise: BackgroundNoise(levelDBFS: -90)), seed: 7)
        }
        let fake = PerChannelFakeAudio([0: sys(refColour), 1: sys(dutColour)])
        MPCalEnvironment.audioRunner = fake
        let out = path("dut.txt"), savedDut = path("dut.json"), savedRef = path("ref.json")
        let r = mpcal(measureBase + ["--method", "side-by-side", "--reference-channel", "0", "--reference-cal", try writeRefCal(),
                                     "--level=-20", "--duration", "2", "--save", out, "--save-dut", savedDut, "--save-reference", savedRef])
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertEqual(fake.calls.count, 1, "one sweep")
        XCTAssertEqual(fake.calls[0].inputChannels, [1, 0], "DUT first, reference second, recorded together")
        XCTAssertEqual(fake.calls[0].maxOutputGainDB, -20)
        XCTAssertTrue(r.out.contains("About to play"), r.out)
        let cal = try MicCalibration.load(contentsOf: URL(fileURLWithPath: out))
        let truth = sys(dutColour).trueResponse(on: [100, 1000, 3000, 7500, 12_000], sampleRate: 48_000, components: [.microphoneColouration])
        for (i, f) in truth.frequencies.enumerated() {
            XCTAssertEqual(cal.deviation(at: f), truth.magnitudeDB[i] - truth.magnitudeDB[1], accuracy: 0.2, "\(f) Hz")
        }
        let refDoc = try MeasurementDocument.load(savedRef)
        XCTAssertNotNil(refDoc.micCalibration, "the saved reference carries its calibration")
        XCTAssertEqual(try MeasurementDocument.load(savedDut).capture?.inputChannel, 1)

        // The saved pair re-derives offline to the same file content.
        let again = path("again.txt")
        XCTAssertEqual(mpcal(["miccal", "derive", "--method", "side-by-side", "--dut", savedDut, "--reference", savedRef,
                              "--reference-cal", try writeRefCal(), "--save", again]).code, 0)
        let cal2 = try MicCalibration.load(contentsOf: URL(fileURLWithPath: again))
        XCTAssertEqual(cal2.deviation(at: 7500), cal.deviation(at: 7500), accuracy: 1e-3)
    }

    func testMeasureKnownResponse() throws {
        let speaker = SimScenario.bookshelfSpeaker
        let flat = SimulatedSystem(loudspeaker: speaker, interface: AudioInterface(latencySamples: 100), seed: 3)
        let known = try writeDoc("known", flat.trueResponse(on: grid, sampleRate: 48_000).withoutPhase())
        var dut = flat
        dut.microphone = Microphone(colouration: SimScenario.colouredMicResponse)
        MPCalEnvironment.audioRunner = PerChannelFakeAudio([1: dut])
        let r = mpcal(measureBase + ["--method", "known-response", "--known", known, "--level=-20", "--duration", "2", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        let j = try r.json()
        XCTAssertEqual(j["method"] as? String, "knownResponse")
        let pts = try XCTUnwrap(j["points"] as? [[String: Any]])
        let near7k5 = try XCTUnwrap(pts.min { abs(($0["frequency"] as! Double) - 7500) < abs(($1["frequency"] as! Double) - 7500) })
        let t = dut.trueResponse(on: [1000, 7500], sampleRate: 48_000, components: [.microphoneColouration]).magnitudeDB
        XCTAssertEqual(near7k5["dB"] as! Double, t[1] - t[0], accuracy: 0.25)
    }
}

private extension FrequencyResponse {
    func withoutPhase() -> FrequencyResponse { FrequencyResponse(frequencies: frequencies, magnitudeDB: magnitudeDB) }
}

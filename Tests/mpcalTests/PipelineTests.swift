import Foundation
import MPCore
import MPFit
import MPProfile
import XCTest
@testable import mpcal

/// Full offline pipeline on synthetic data: known PEQ "speaker" → measurement file → fit to flat →
/// export to every format → import back → verify.
final class PipelineTests: MPCalTestCase {
    /// The synthetic system: what the fitter has to undo.
    static let system: [PEQFilter] = [
        PEQFilter(kind: .peaking, frequency: 120, gainDB: 6, q: 2),
        PEQFilter(kind: .peaking, frequency: 1000, gainDB: -5, q: 1.5),
        PEQFilter(kind: .peaking, frequency: 4000, gainDB: 4, q: 3),
    ]

    private func writeSyntheticMeasurement(_ name: String = "synthetic.json", extraOffset: Double = 0) throws -> String {
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 48)
        var r = FilterCascade.response(filters: Self.system, frequencies: grid, sampleRate: 48_000)
        r = FrequencyResponse(frequencies: r.frequencies, magnitudeDB: r.magnitudeDB.map { $0 - 20 + extraOffset })
        let doc = MeasurementDocument(source: "synthetic", label: "known PEQ cascade", response: r)
        let p = path(name)
        try doc.write(to: URL(fileURLWithPath: p))
        return p
    }

    func testFitExportImportVerifyRoundTrip() throws {
        let m = try writeSyntheticMeasurement()

        // Before correction the measurement is clearly off target.
        let before = mpcal(["verify", "--measurement", m, "--target", "flat", "--band", "50:12k", "--tolerance", "1"])
        XCTAssertEqual(before.code, MPCalExit.verificationFailed, before.out)
        XCTAssertTrue(before.out.contains("FAIL"))

        // Fit to flat, save a profile and export directly.
        let fitR = mpcal(["fit", "--measurement", m, "--target", "flat", "--preset", "generic", "--fmin", "40", "--fmax", "16000",
                          "--name", "Synth", "--save-profile", "--export", "eqapo:\(path("direct.txt"))", "--json"])
        XCTAssertEqual(fitR.code, 0, fitR.err)
        let fit = try fitR.json()
        let after = try XCTUnwrap(fit["after"] as? [String: Any])
        let beforeStats = try XCTUnwrap(fit["before"] as? [String: Any])
        XCTAssertLessThan(try XCTUnwrap(after["rmsDB"] as? Double), 0.5)
        XCTAssertGreaterThan(try XCTUnwrap(beforeStats["rmsDB"] as? Double), 1.5)
        XCTAssertNotNil(fit["profileID"] as? String)
        XCTAssertLessThanOrEqual(try XCTUnwrap(fit["preampDB"] as? Double), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path("direct.txt")))

        let stored = try XCTUnwrap(ProfileStore(directory: store).loadAll().profiles.first { $0.name == "Synth" })
        XCTAssertEqual(stored.targetID, "flat")
        XCTAssertNotNil(stored.targetCurve)
        XCTAssertEqual(stored.measurements.count, 1)
        XCTAssertNotNil(stored.measurements.first?.predictedCorrected)
        XCTAssertEqual(stored.source, .measured)

        // Corrected (profile applied) measurement passes.
        let ok = mpcal(["verify", "--measurement", m, "--target", "flat", "--profile", "Synth", "--band", "50:12k",
                        "--tolerance", "1", "--json"])
        XCTAssertEqual(ok.code, 0, ok.out + ok.err)
        let v = try ok.json()
        XCTAssertEqual(v["pass"] as? Bool, true)
        let bands = try XCTUnwrap(v["bands"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(bands.count, 7)
        XCTAssertTrue(bands.allSatisfy { $0["pass"] as? Bool == true })

        // Export to every format and import the text formats back.
        for format in ["eqapo", "rew", "camilladsp", "mpprofile"] {
            let file = path("synth.\(format)")
            XCTAssertEqual(mpcal(["profile", "export", "Synth", "--format", format, "--out", file]).code, 0, format)
            let imp = mpcal(["profile", "import", file, "--name", "Back-\(format)", "--json"])
            XCTAssertEqual(imp.code, 0, "\(format): \(imp.err)")
            XCTAssertEqual((try imp.json()["format"] as? String).map { $0 }, [
                "eqapo": "equalizerAPO", "rew": "rewFilters", "camilladsp": "camillaDSP", "mpprofile": "native"][format],
                "auto-detected format")
            let back = try XCTUnwrap(ProfileStore(directory: store).loadAll().profiles.first { $0.name == "Back-\(format)" })
            XCTAssertEqual(back.filters.count, stored.filters.count, format)
            for (a, b) in zip(back.filters, stored.filters) {
                XCTAssertEqual(a.kind, b.kind, format)
                XCTAssertEqual(a.frequency, b.frequency, accuracy: max(0.01, b.frequency * (format == "rew" ? 6e-4 : 1e-4)), format)  // REW: ~4 significant digits
                XCTAssertEqual(a.gainDB, b.gainDB, accuracy: 0.01, format)
                XCTAssertEqual(a.q, b.q, accuracy: max(0.001, b.q * 1e-3), format)
            }
            XCTAssertEqual(back.preampDB, stored.preampDB, accuracy: 0.01, format)
            let reverify = mpcal(["verify", "--measurement", m, "--target", "flat", "--profile", "Back-\(format)",
                                  "--band", "50:12k", "--tolerance", "1"])
            XCTAssertEqual(reverify.code, 0, "\(format): \(reverify.out)")
        }

        // FIR export: the impulse response's magnitude matches the PEQ cascade (+ preamp).
        let wav = path("synth.wav")
        XCTAssertEqual(mpcal(["profile", "export", "Synth", "--format", "fir-wav", "--out", wav, "--fir-length", "16384"]).code, 0)
        let audio = try WAV.read(url: URL(fileURLWithPath: wav))
        XCTAssertEqual(audio.channels.count, 1)
        XCTAssertEqual(audio.frameCount, 16384)
        let freqs: [Double] = [50, 120, 500, 1000, 4000, 10_000]
        let firMag = MinimumPhaseFIR.magnitudeDB(taps: audio.channels[0], at: freqs, sampleRate: 48_000)
        let iir = FilterCascade.response(filters: stored.filters, preampDB: stored.preampDB, frequencies: freqs, sampleRate: 48_000)
        for (i, f) in freqs.enumerated() {
            XCTAssertEqual(firMag[i], iir.magnitudeDB[i], accuracy: 0.3, "FIR at \(f) Hz")
        }

        // .mpprofile file can be used directly by verify.
        XCTAssertEqual(mpcal(["verify", "--measurement", m, "--target", "flat", "--profile", path("synth.mpprofile"),
                              "--band", "50:12k", "--tolerance", "1"]).code, 0)
    }

    func testFitHumanOutputAndExportAllFormats() throws {
        let m = try writeSyntheticMeasurement()
        var args = ["fit", "--measurement", m, "--target", "flat", "--preset", "generic", "--fmin", "40", "--fmax", "16000"]
        for f in ExportFormat.allCases { args += ["--export", "\(f.rawValue):\(path("all.\(f.rawValue)"))"] }
        let r = mpcal(args)
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertTrue(r.out.contains("Preamp:"))
        XCTAssertTrue(r.out.contains("Error vs target: RMS"))
        XCTAssertTrue(r.out.contains("peaking"))
        for f in ExportFormat.allCases {
            XCTAssertTrue(FileManager.default.fileExists(atPath: path("all.\(f.rawValue)")), f.rawValue)
        }
        XCTAssertTrue(ProfileStore(directory: store).loadAll().profiles.isEmpty, "no --save-profile, nothing stored")
    }

    func testFitPresetFollowsTargetCategory() throws {
        let m = try writeSyntheticMeasurement()
        let hp = try mpcal(["fit", "--measurement", m, "--target", "headphone.harman-oe-2018", "--json"]).json()
        XCTAssertEqual(hp["preset"] as? String, "headphone")
        let room = try mpcal(["fit", "--measurement", m, "--target", "room.harman-style", "--json"]).json()
        XCTAssertEqual(room["preset"] as? String, "room")
        let cfg = try XCTUnwrap(room["config"] as? [String: Any])
        XCTAssertEqual(cfg["maxBoostDB"] as? Double, 3)
    }

    func testFitAcceptsTargetFileAndResponseTable() throws {
        let csv = path("meas.csv")
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 12)
        let r = FilterCascade.response(filters: Self.system, frequencies: grid, sampleRate: 48_000)
        try zip(r.frequencies, r.magnitudeDB).map { "\($0),\($1)" }.joined(separator: "\n")
            .write(toFile: csv, atomically: true, encoding: .utf8)
        let target = path("target.csv")
        try "20,0\n20000,0\n".write(toFile: target, atomically: true, encoding: .utf8)
        let out = mpcal(["fit", "--measurement", csv, "--target", target, "--preset", "generic", "--json"])
        XCTAssertEqual(out.code, 0, out.err)
        XCTAssertEqual(mpcal(["fit", "--measurement", path("nope.json"), "--target", "flat"]).code, 1)
        XCTAssertEqual(mpcal(["fit", "--measurement", csv, "--target", "no.such.target"]).code, 1)
    }

    func testAverageOfMeasurements() throws {
        let a = try writeSyntheticMeasurement("a.json", extraOffset: 2)
        let b = try writeSyntheticMeasurement("b.json", extraOffset: -2)
        let out = path("avg.json")
        let r = mpcal(["average", a, b, "--save", out, "--align", "200:2000", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        let doc = try MeasurementDocument.load(out)
        XCTAssertEqual(doc.source, "average")
        XCTAssertEqual(doc.averagedFrom, [a, b])
        let single = try MeasurementDocument.load(a).response
        // With band alignment both inputs are shifted to their common mean: avg == input − 2 dB.
        for i in stride(from: 0, to: single.count, by: 50) {
            XCTAssertEqual(doc.response.magnitudeDB[i], single.magnitudeDB[i] - 2, accuracy: 1e-6)
        }
        XCTAssertEqual(mpcal(["average", a, b, "--method", "vector"]).code, MPCalExit.usage, "no phase → usage error")
    }

    func testVerifyCompareLogic() throws {
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 24)
        let flat = FrequencyResponse(frequencies: grid, magnitudeDB: grid.map { _ in 7 })  // offset only
        let (ok, _) = try VerifyCommand.compare(response: flat, target: FrequencyResponse(frequencies: grid, magnitudeDB: grid.map { _ in 0 }),
                                                band: nil, align: nil, smoothing: .none, tolerance: 0.5, rmsTolerance: 0.1)
        XCTAssertTrue(ok.pass)
        XCTAssertEqual(ok.targetOffsetDB, 7, accuracy: 1e-9)
        XCTAssertEqual(ok.bandMin, 20); XCTAssertEqual(ok.bandMax, 20_000)
        let bump = FrequencyResponse(frequencies: grid, magnitudeDB: grid.map { abs(log2($0 / 4000)) < 0.25 ? 5 : 0 })
        let (bad, _) = try VerifyCommand.compare(response: bump, target: FrequencyResponse(frequencies: grid, magnitudeDB: grid.map { _ in 0 }),
                                                 band: FrequencyBand(low: 100, high: 10_000), align: nil, smoothing: .none,
                                                 tolerance: 3, rmsTolerance: nil)
        XCTAssertFalse(bad.pass)
        XCTAssertEqual(bad.bands.filter { !$0.pass }.map(\.centerFrequency), [4000])
    }
}

/// `measure` end to end through the fake audio runner (no audio I/O): flat loop and a coloured "speaker".
final class MeasureWithFakeAudioTests: MPCalTestCase {
    func testFakeLoopIsFlatAndSavesEverything() throws {
        let save = path("m.json"), wav = path("m.wav")
        let r = mpcal(["measure", "--output", "Fake Loop", "--out-channel", "2", "--input", "Fake Loop", "--in-channel", "3",
                       "--loopback-channel", "4", "--level=-40", "--duration", "1", "--save", save, "--save-wav", wav,
                       "--label", "fake"])
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertTrue(r.out.contains("Verdict:"))
        XCTAssertEqual(audio.calls.first?.configuration.inputChannels, [3, 4])
        let doc = try MeasurementDocument.load(save)
        XCTAssertEqual(doc.source, "measure")
        XCTAssertEqual(doc.label, "fake")
        XCTAssertEqual(doc.capture?.output.uid, "fake-loop-uid")
        XCTAssertEqual(doc.capture?.outputChannel, 2)
        XCTAssertEqual(doc.capture?.loopbackChannel, 4)
        XCTAssertEqual(doc.sweep?.amplitudeDBFS, -40)
        XCTAssertEqual(doc.latencySamples, 128)
        XCTAssertEqual(doc.acousticDelaySamples, 0)
        XCTAssertNotEqual(doc.quality?.verdict, "fail")
        for f in [50.0, 100, 1000, 10_000, 16_000] {
            XCTAssertEqual(try XCTUnwrap(doc.response.magnitude(at: f)), 0, accuracy: 0.2, "\(f) Hz")
        }
        let audioFile = try WAV.read(url: URL(fileURLWithPath: wav))
        XCTAssertEqual(audioFile.channels.count, 2)

        // The saved WAV + measurement re-analyse identically offline.
        let again = path("again.json")
        let a = mpcal(["analyze", "--recording", wav, "--channel", "0", "--sweep-config", save, "--save", again])
        XCTAssertEqual(a.code, 0, a.err)
        let d2 = try MeasurementDocument.load(again)
        XCTAssertEqual(d2.response.magnitudeDB.count, doc.response.magnitudeDB.count)
        for (x, y) in zip(d2.response.magnitudeDB, doc.response.magnitudeDB) { XCTAssertEqual(x, y, accuracy: 1e-6) }
    }

    func testMicCalIsApplied() throws {
        let cal = path("cal.txt")
        try "\"Sens Factor =-1.5dB, SERNO: 7000001\"\n20 0\n1000 0\n5000 3\n20000 3\n".write(toFile: cal, atomically: true, encoding: .utf8)
        let save = path("m.json")
        XCTAssertEqual(mpcal(["measure", "--output", "fake-loop-uid", "--out-channel", "0", "--input", "fake-loop-uid",
                              "--in-channel", "1", "--level=-30", "--duration", "1", "--mic-cal", cal, "--save", save]).code, 0)
        let doc = try MeasurementDocument.load(save)
        XCTAssertNotNil(doc.uncalibratedResponse)
        XCTAssertEqual(doc.micCalibration?.serialNumber, "7000001")
        XCTAssertEqual(try XCTUnwrap(doc.response.magnitude(at: 10_000)), -3, accuracy: 0.2, "mic over-read is subtracted")
        XCTAssertEqual(try XCTUnwrap(doc.response.magnitude(at: 500)), 0, accuracy: 0.2)
    }

    func testColouredFakeSpeakerFitsBackToFlat() throws {
        let speaker: [PEQFilter] = [PEQFilter(kind: .peaking, frequency: 300, gainDB: 5, q: 2),
                                    PEQFilter(kind: .peaking, frequency: 3000, gainDB: -4, q: 1.5)]
        audio.process = { signal in
            var buf = [signal]
            BiquadProcessor(channelCount: 1, filters: speaker, sampleRate: 48_000).process(&buf)
            return buf[0]
        }
        let save = path("m.json")
        XCTAssertEqual(mpcal(["measure", "--output", "Fake Loop", "--out-channel", "0", "--input", "Fake Loop", "--in-channel", "0",
                              "--level=-20", "--duration", "2", "--save", save]).code, 0)
        let doc = try MeasurementDocument.load(save)
        XCTAssertEqual(try XCTUnwrap(doc.response.magnitude(at: 300)), 5, accuracy: 0.3)
        let fit = mpcal(["fit", "--measurement", save, "--target", "flat", "--preset", "generic", "--fmin", "50", "--fmax", "15000",
                         "--save-profile", "--name", "Fake"])
        XCTAssertEqual(fit.code, 0, fit.err)
        XCTAssertEqual(mpcal(["verify", "--measurement", save, "--target", "flat", "--profile", "Fake", "--band", "60:12k",
                              "--tolerance", "1"]).code, 0)
    }
}

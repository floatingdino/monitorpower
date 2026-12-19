import RTCore
import RTProfile
import XCTest
@testable import rtcal

/// T80: `rtcal fit --phase` — off unless asked for, positions read from an `average`, refusal reasons, export warnings.
final class T80PhaseCommandTests: RTCalTestCase {
    static let fs = 48_000.0

    /// Three positions of a speaker (4th-order 45 Hz roll-off, a position-specific peak) with an optional
    /// second-order all-pass at `allPassHz`, written as sweep measurement files with phase.
    private func writePositions(prefix: String, allPassHz: Double?, method: String? = nil, phase: Bool = true) throws -> [String] {
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 48)
        let extras: [PEQFilter] = [PEQFilter(kind: .peaking, frequency: 62, gainDB: 5, q: 6),
                                   PEQFilter(kind: .peaking, frequency: 71, gainDB: -6, q: 5),
                                   PEQFilter(kind: .peaking, frequency: 130, gainDB: -3, q: 5)]
        return try extras.enumerated().map { i, extra in
            let filters = [PEQFilter(kind: .highPass, frequency: 45, gainDB: 0, q: 0.54),
                           PEQFilter(kind: .highPass, frequency: 45, gainDB: 0, q: 1.31), extra]
            var mag: [Double] = [], ph: [Double] = []
            for f in grid {
                let h = FilterCascade.complexResponse(filters: filters, at: f, sampleRate: Self.fs)
                var p = h.phase * 180 / Double.pi
                if let f0 = allPassHz {
                    // Second-order all-pass, Q 0.707: phase −2·atan2((f/f0)/Q, 1 − (f/f0)²).
                    let x = f / f0
                    p -= 2 * atan2(x / 0.7071, 1 - x * x) * 180 / Double.pi
                }
                mag.append(20 * log10(max(h.magnitude, 1e-12)) - 20)
                ph.append(FrequencyResponse.wrapPhase(p))
            }
            var doc = MeasurementDocument(source: "synthetic", label: "position \(i + 1)",
                                          response: FrequencyResponse(frequencies: grid, magnitudeDB: mag, phaseDeg: phase ? ph : nil))
            doc.method = method
            let file = path("\(prefix)\(i + 1).json")
            try doc.write(to: URL(fileURLWithPath: file))
            return file
        }
    }

    private func average(_ files: [String], to name: String) throws -> String {
        let out = path(name)
        let r = rtcal(["average"] + files + ["--save", out])
        XCTAssertEqual(r.code, 0, r.err)
        return out
    }

    func testOffByDefault() throws {
        let avg = try average(try writePositions(prefix: "p", allPassHz: 100), to: "avg.json")
        let r = rtcal(["fit", "--measurement", avg, "--target", "flat", "--save-profile", "--name", "Plain", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertNil(try r.json()["phase"], "no phase object without --phase")
        let p = try XCTUnwrap(try ProfileStore(directory: store).loadAll().profiles.first { $0.name == "Plain" })
        XCTAssertNil(p.phaseCorrection)
    }

    func testFitsFromTheAveragesPositionsAndStoresIt() throws {
        let avg = try average(try writePositions(prefix: "p", allPassHz: 100), to: "avg.json")
        let rew = path("out.txt"), wav = path("out.wav"), native = path("out.rtprofile")
        let r = rtcal(["fit", "--measurement", avg, "--target", "flat", "--phase", "--save-profile", "--name", "Phased",
                       "--export", "rew:\(rew)", "--export", "fir-wav:\(wav)", "--export", "rtprofile:\(native)", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        let phase = try XCTUnwrap(try r.json()["phase"] as? [String: Any])
        XCTAssertEqual(phase["applied"] as? Bool, true)
        XCTAssertEqual(phase["positions"] as? Int, 3)
        let latency = try XCTUnwrap(phase["latencyMS"] as? Double)
        XCTAssertGreaterThan(latency, 0)
        XCTAssertLessThanOrEqual(latency, 20)
        XCTAssertGreaterThan(try XCTUnwrap(phase["maxCorrectionDeg"] as? Double), 180)
        let p = try XCTUnwrap(try ProfileStore(directory: store).loadAll().profiles.first { $0.name == "Phased" })
        let pc = try XCTUnwrap(p.activePhaseCorrection)
        XCTAssertEqual(pc.latencyMS, latency)
        XCTAssertTrue(pc.isLinked)
        // Exports: the filter-text format warns, the FIR says it carries it, the native file holds it.
        XCTAssertTrue(r.err.contains("REW") && r.err.contains("cannot hold the phase correction"), r.err)
        XCTAssertTrue(r.err.contains("The FIR includes the phase correction"), r.err)
        XCTAssertEqual(try NativeProfileCodec.read(from: URL(fileURLWithPath: native)).phaseCorrection, pc)

        let text = rtcal(["fit", "--measurement", avg, "--target", "flat", "--phase"])
        XCTAssertTrue(text.out.contains("Phase correction: on, ") && text.out.contains("ms of latency"), text.out)
        let show = rtcal(["profile", "show", "Phased"])
        XCTAssertTrue(show.out.contains("Phase correction: ") && show.out.contains("ms latency"), show.out)
    }

    func testRefusalsAreReportedAndTheEQStillFits() throws {
        let files = try writePositions(prefix: "p", allPassHz: 100)
        // One position.
        var r = rtcal(["fit", "--measurement", files[0], "--target", "flat", "--phase", "--save-profile", "--name", "One", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        var phase = try XCTUnwrap(try r.json()["phase"] as? [String: Any])
        XCTAssertEqual(phase["applied"] as? Bool, false)
        XCTAssertTrue((phase["reason"] as? String)?.contains("at least 3 microphone positions") ?? false, "\(phase)")
        XCTAssertNil(phase["latencyMS"])
        XCTAssertFalse((try r.json()["filters"] as? [Any])?.isEmpty ?? true, "the EQ is still fitted")
        XCTAssertNil(try XCTUnwrap(try ProfileStore(directory: store).loadAll().profiles.first { $0.name == "One" }).phaseCorrection)
        let text = rtcal(["fit", "--measurement", files[0], "--target", "flat", "--phase"])
        XCTAssertTrue(text.out.contains("Phase correction: not applied. Phase correction needs at least 3"), text.out)

        // Moving-mic / magnitude-only positions.
        let mm = try average(try writePositions(prefix: "m", allPassHz: 100, method: "moving-mic", phase: false), to: "mm.json")
        r = rtcal(["fit", "--measurement", mm, "--target", "flat", "--phase", "--json"])
        phase = try XCTUnwrap(try r.json()["phase"] as? [String: Any])
        XCTAssertEqual(phase["applied"] as? Bool, false)
        XCTAssertTrue((phase["reason"] as? String)?.contains("magnitude only") ?? false, "\(phase)")

        // Nothing to correct: a minimum-phase speaker.
        let plain = try average(try writePositions(prefix: "n", allPassHz: nil), to: "plain.json")
        r = rtcal(["fit", "--measurement", plain, "--target", "flat", "--phase", "--json"])
        phase = try XCTUnwrap(try r.json()["phase"] as? [String: Any])
        XCTAssertEqual(phase["applied"] as? Bool, false)
        XCTAssertTrue((phase["reason"] as? String)?.contains("not needed") ?? false, "\(phase)")

        // An averaged file whose inputs are gone.
        let gone = try average(try writePositions(prefix: "g", allPassHz: 100), to: "gone.json")
        for i in 1...3 { try FileManager.default.removeItem(atPath: path("g\(i).json")) }
        r = rtcal(["fit", "--measurement", gone, "--target", "flat", "--phase", "--json"])
        phase = try XCTUnwrap(try r.json()["phase"] as? [String: Any])
        XCTAssertTrue((phase["reason"] as? String)?.contains("cannot be read") ?? false, "\(phase)")
    }

    func testLeftRightNeedsBothSides() throws {
        let l = try average(try writePositions(prefix: "l", allPassHz: 100), to: "l.json")
        let rFiles = try writePositions(prefix: "r", allPassHz: 140)
        let rAvg = try average(rFiles, to: "r.json")
        var r = rtcal(["fit", "--measurement-left", l, "--measurement-right", rAvg, "--target", "flat", "--phase",
                       "--save-profile", "--name", "LR", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        var phase = try XCTUnwrap(try r.json()["phase"] as? [String: Any])
        XCTAssertEqual(phase["applied"] as? Bool, true, "\(phase)")
        XCTAssertEqual(phase["perChannel"] as? Bool, true)
        let p = try XCTUnwrap(try ProfileStore(directory: store).loadAll().profiles.first { $0.name == "LR" })
        XCTAssertFalse(try XCTUnwrap(p.activePhaseCorrection).isLinked)

        r = rtcal(["fit", "--measurement-left", l, "--measurement-right", rFiles[0], "--target", "flat", "--phase", "--json"])
        phase = try XCTUnwrap(try r.json()["phase"] as? [String: Any])
        XCTAssertEqual(phase["applied"] as? Bool, false)
        XCTAssertTrue((phase["reason"] as? String)?.hasPrefix("Right speaker: ") ?? false, "\(phase)")
    }
}

import XCTest
@testable import rtcal

/// T38: `rtcal measure --method moving-mic` against fake devices and the fake audio runner (no sound).
final class T38MovingMicCommandTests: RTCalTestCase {
    private func args(output: String = "Fake Loop", level: String = "-30", extra: [String] = []) -> [String] {
        ["measure", "--method", "moving-mic", "--output", output, "--out-channel", "0", "--input", output,
         "--in-channel", "0", "--level=\(level)", "--capture", "5"] + extra
    }

    func testDryRunPrintsThePlanAndPlaysNothing() throws {
        let r = rtcal(args(extra: ["--dry-run", "--json"]))
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertTrue(audio.calls.isEmpty)
        XCTAssertTrue(r.err.contains("periodic pink noise"), r.err)
        let j = try r.json()
        XCTAssertEqual(j["dryRun"] as? Bool, true)
        let plan = try XCTUnwrap(j["plan"] as? [String: Any])
        XCTAssertEqual(plan["method"] as? String, "moving-mic")
        XCTAssertEqual(plan["levelDBFS"] as? Double, -30)
        XCTAssertEqual(plan["captureSeconds"] as? Double, 5)
        XCTAssertEqual((plan["noise"] as? [String: Any])?["periodSamples"] as? Int, 32768)
        let text = rtcal(args(extra: ["--dry-run"]))
        XCTAssertEqual(text.code, 0)
        XCTAssertTrue(text.out.contains("Dry run: nothing was played."), text.out)
    }

    func testSameSafetyRefusalsAsSweeps() {
        XCTAssertEqual(rtcal(args(output: "Fake Speakers USB")).code, RTCalExit.safetyRefusal)
        XCTAssertEqual(rtcal(args(output: "Fake Speakers USB", extra: ["--dry-run"])).code, RTCalExit.safetyRefusal)
        XCTAssertEqual(rtcal(args(level: "-3")).code, RTCalExit.safetyRefusal)
        XCTAssertEqual(rtcal(args(extra: ["--capture", "2"])).code, RTCalExit.usage)
        XCTAssertEqual(rtcal(["measure", "--method", "chirp", "--output", "Fake Loop", "--out-channel", "0", "--input", "Fake Loop",
                              "--in-channel", "0", "--level=-30"]).code, RTCalExit.usage)
        XCTAssertTrue(audio.calls.isEmpty)
    }

    func testMeasuresSavesAndCapsTheLevel() throws {
        audio.process = { $0.map { $0 * 0.5 } }   // −6 dB acoustic path
        let save = path("mm.json")
        let r = rtcal(args(extra: ["--save", save, "--json"]))
        XCTAssertEqual(r.code, 0, r.err)
        let call = try XCTUnwrap(audio.calls.first)
        XCTAssertEqual(audio.calls.count, 1, "one continuous capture")
        XCTAssertEqual(call.configuration.maxOutputGainDB, -30)
        XCTAssertEqual(call.configuration.tailSeconds, 0)
        XCTAssertTrue(call.stderrAtCall.contains("About to record") || call.stdoutAtCall.contains("About to record"))
        let doc = try MeasurementDocument.load(save)
        XCTAssertEqual(doc.method, "moving-mic")
        XCTAssertEqual(doc.movingMic?.reference, "generated")
        XCTAssertNil(doc.response.phaseDeg)
        XCTAssertNil(doc.latencySamples)
        XCTAssertNil(doc.acousticDelaySamples)
        XCTAssertEqual(doc.response.meanLevel(in: 200...2000)!, -6.02, accuracy: 0.1)
        XCTAssertNotNil(doc.quality)
        // The saved file feeds `fit` like a sweep measurement.
        let fit = rtcal(["fit", "--measurement", save, "--target", "flat"])
        XCTAssertEqual(fit.code, 0, fit.err)
    }

    func testLoopbackReference() throws {
        audio.process = { $0.map { $0 * 0.5 } }
        let r = rtcal(args(extra: ["--loopback-channel", "1", "--json"]))
        XCTAssertEqual(r.code, 0, r.err)
        let j = try r.json()
        XCTAssertEqual(j["method"] as? String, "moving-mic")
        XCTAssertEqual((j["movingMic"] as? [String: Any])?["reference"] as? String, "loopback")
    }
}

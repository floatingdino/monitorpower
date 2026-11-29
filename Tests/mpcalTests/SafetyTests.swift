import XCTest
@testable import mpcal

/// Audio-safety behaviour of `measure`. All of these run against fake devices and a fake audio
/// runner; nothing here can make a sound.
final class SafetyTests: MPCalTestCase {
    private func measureArgs(output: String, level: String? = "-40", extra: [String] = []) -> [String] {
        var a = ["measure", "--output", output, "--out-channel", "0", "--input", output, "--in-channel", "0", "--duration", "0.5"]
        if let level { a += ["--level=\(level)"] }
        return a + extra
    }

    func testRefusesPhysicalOutputWithoutFlag() {
        let r = mpcal(measureArgs(output: "Fake Speakers USB"))
        XCTAssertEqual(r.code, MPCalExit.safetyRefusal)
        XCTAssertTrue(r.err.contains("--allow-physical-output"), r.err)
        XCTAssertFalse(r.out.contains("About to play"), "must refuse before announcing/playing")
        XCTAssertTrue(audio.calls.isEmpty, "audio runner must not be called")
    }

    func testRefusesPhysicalOutputSelectedByUID() {
        XCTAssertEqual(mpcal(measureArgs(output: "fake-usb-uid")).code, MPCalExit.safetyRefusal)
        XCTAssertEqual(mpcal(measureArgs(output: "fake-builtin", extra: [])).code, MPCalExit.safetyRefusal)
        XCTAssertTrue(audio.calls.isEmpty)
    }

    func testAggregateCountsAsPhysical() {
        let r = mpcal(measureArgs(output: "Fake Aggregate"))
        XCTAssertEqual(r.code, MPCalExit.safetyRefusal)
        XCTAssertTrue(audio.calls.isEmpty)
    }

    func testRefusesPhysicalEvenInDryRunWithoutFlag() {
        XCTAssertEqual(mpcal(measureArgs(output: "Fake Speakers USB", extra: ["--dry-run"])).code, MPCalExit.safetyRefusal)
    }

    func testRefusesLevelAboveMinus6() {
        // T23: an over-limit level is an audio-safety refusal (exit 3), not a usage error.
        for level in ["-5.9", "0", "6", "-3"] {
            let r = mpcal(measureArgs(output: "Fake Loop", level: level))
            XCTAssertEqual(r.code, MPCalExit.safetyRefusal, "level \(level)")
            XCTAssertTrue(r.err.contains("safety limit"), r.err)
            XCTAssertFalse(r.out.contains("About to play"))
        }
        let j = mpcal(measureArgs(output: "Fake Loop", level: "-3", extra: ["--json", "--dry-run"]))
        XCTAssertEqual(j.code, MPCalExit.safetyRefusal)
        XCTAssertTrue(j.err.contains("\"safety-refusal\""), j.err)
        XCTAssertEqual(mpcal(measureArgs(output: "Fake Loop", level: "nan")).code, MPCalExit.usage)
        XCTAssertTrue(audio.calls.isEmpty)
    }

    func testRefusesMissingLevel() {
        let r = mpcal(measureArgs(output: "Fake Loop", level: nil))
        XCTAssertEqual(r.code, MPCalExit.usage)
        XCTAssertTrue(r.err.contains("--level"), r.err)
        XCTAssertTrue(audio.calls.isEmpty)
    }

    func testLevelChecksDirectly() {
        XCTAssertNoThrow(try MeasureSafety.checkLevel(-6))
        XCTAssertNoThrow(try MeasureSafety.checkLevel(-80))
        XCTAssertThrowsError(try MeasureSafety.checkLevel(-5.99))
        XCTAssertThrowsError(try MeasureSafety.checkLevel(.infinity))
        let phys = FakeDevices.standard.list[0], virt = FakeDevices.standard.list[1]
        XCTAssertThrowsError(try MeasureSafety.checkOutput(phys, allowPhysical: false)) {
            XCTAssertEqual(($0 as? CLIError)?.exitCode, MPCalExit.safetyRefusal)
        }
        XCTAssertNoThrow(try MeasureSafety.checkOutput(phys, allowPhysical: true))
        XCTAssertNoThrow(try MeasureSafety.checkOutput(virt, allowPhysical: false))
    }

    func testVirtualOutputAnnouncesBeforePlayingAndCapsLevel() throws {
        let r = mpcal(measureArgs(output: "Fake Loop"))
        XCTAssertEqual(r.code, 0, r.err)
        let call = try XCTUnwrap(audio.calls.first)
        XCTAssertEqual(audio.calls.count, 1)
        XCTAssertTrue(call.stdoutAtCall.contains("About to play"), "announcement printed before playback")
        XCTAssertTrue(call.stdoutAtCall.contains("Fake Loop"))
        XCTAssertTrue(call.stdoutAtCall.contains("-40.0 dBFS"))
        XCTAssertEqual(call.configuration.maxOutputGainDB, -40, "PlayRecordSession ceiling = requested level")
        XCTAssertFalse(call.configuration.allowPhysicalOutput, "virtual output never sets allowPhysicalOutput")
        XCTAssertEqual(call.configuration.outputDeviceUID, "fake-loop-uid")
        XCTAssertEqual(call.configuration.outputChannels, [0])
    }

    func testJSONModeAnnouncesOnStderr() throws {
        let r = mpcal(measureArgs(output: "Fake Loop", extra: ["--json"]))
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertTrue(audio.calls[0].stderrAtCall.contains("About to play"))
        XCTAssertFalse(r.out.contains("About to play"))
        XCTAssertNotNil(try r.json()["response"])
    }

    func testPhysicalOutputWithFlagDryRunDoesNotPlay() throws {
        let r = mpcal(measureArgs(output: "Fake Speakers USB", extra: ["--allow-physical-output", "--dry-run", "--json"]))
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertTrue(audio.calls.isEmpty)
        XCTAssertTrue(r.err.contains("PHYSICAL device"))
        let plan = try XCTUnwrap(try r.json()["plan"] as? [String: Any])
        XCTAssertEqual(plan["levelDBFS"] as? Double, -40)
    }

    func testPhysicalOutputWithFlagPassesFlagThrough() throws {
        // Fake runner only: verifies the flag reaches PlayRecordSession's own guard.
        let r = mpcal(measureArgs(output: "Fake Speakers USB", extra: ["--allow-physical-output"]))
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertEqual(audio.calls.count, 1)
        XCTAssertTrue(audio.calls[0].configuration.allowPhysicalOutput)
        XCTAssertTrue(audio.calls[0].stdoutAtCall.contains("PHYSICAL device"))
    }

    func testRejectsMismatchedRatesAndBadChannelsBeforePlaying() {
        let r1 = mpcal(["measure", "--output", "Fake Loop", "--out-channel", "0", "--input", "Slow Loop", "--in-channel", "0",
                        "--level=-40"])
        XCTAssertEqual(r1.code, MPCalExit.usage); XCTAssertTrue(r1.err.contains("never changes rates"), r1.err)
        let r2 = mpcal(measureArgs(output: "Fake Loop", extra: ["--out-channel", "8"]))
        XCTAssertNotEqual(r2.code, 0)
        let r3 = mpcal(["measure", "--output", "Fake Loop", "--out-channel", "0", "--input", "Fake Loop", "--in-channel", "9",
                        "--level=-40"])
        XCTAssertEqual(r3.code, MPCalExit.usage)
        XCTAssertTrue(audio.calls.isEmpty)
    }

    func testDeviceResolution() throws {
        let list = FakeDevices.standard.list
        XCTAssertEqual(try DeviceResolver.resolve("fake-loop-uid", among: list, direction: .output).name, "Fake Loop")
        XCTAssertEqual(try DeviceResolver.resolve("fake loop", among: list, direction: .output).uid, "fake-loop-uid")
        XCTAssertEqual(try DeviceResolver.resolve("Speakers", among: list, direction: .output).uid, "fake-usb-uid")
        XCTAssertThrowsError(try DeviceResolver.resolve("Loop", among: list, direction: .output))  // Fake Loop + Slow Loop
        XCTAssertThrowsError(try DeviceResolver.resolve("Built-in", among: list, direction: .input))  // no inputs
        XCTAssertThrowsError(try DeviceResolver.resolve("nothing", among: list, direction: .any))
    }
}

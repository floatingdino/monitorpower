import CoreAudio
import XCTest
@testable import MPAudio

final class PlayRecordTests: XCTestCase {
    // MARK: Validation (no I/O)

    func testRefusesPhysicalOutputByDefault() throws {
        guard let physical = try AudioDevice.outputs().first(where: { !$0.isVirtual && !$0.isAggregate }) else {
            throw XCTSkip("no physical output device")
        }
        let cfg = PlayRecordSession.Configuration(
            outputDeviceUID: physical.uid, outputChannels: [0],
            inputDeviceUID: physical.uid, inputChannels: [0],
            sampleRate: physical.nominalSampleRate, maxOutputGainDB: PlayRecordSession.conservativeMaxOutputGainDB)
        XCTAssertThrowsError(try PlayRecordSession(cfg).run(signal: [0.1, 0.2])) { err in
            XCTAssertEqual(err as? MPAudioError, .physicalOutputNotAllowed(deviceUID: physical.uid))
        }
    }

    func testRejectsPositiveCeilingBadChannelsAndRateMismatch() throws {
        guard let wing = TestEnv.loopbackDevice() else { throw XCTSkip("Wing Simulator not installed") }
        func cfg(gain: Double = -40, outCh: [Int] = [0], rate: Double? = nil) -> PlayRecordSession.Configuration {
            .init(outputDeviceUID: wing.uid, outputChannels: outCh, inputDeviceUID: wing.uid, inputChannels: [0],
                  sampleRate: rate ?? wing.nominalSampleRate, maxOutputGainDB: gain)
        }
        XCTAssertThrowsError(try PlayRecordSession(cfg(gain: 3)).run(signal: [0]))
        XCTAssertThrowsError(try PlayRecordSession(cfg(outCh: [wing.outputChannels])).run(signal: [0])) {
            guard case .invalidChannel = $0 as? MPAudioError else { return XCTFail("\($0)") }
        }
        let other = wing.nominalSampleRate == 44_100 ? 48_000.0 : 44_100.0
        XCTAssertThrowsError(try PlayRecordSession(cfg(rate: other)).run(signal: [0])) {
            guard case .sampleRateMismatch = $0 as? MPAudioError else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(wing.nominalSampleRate, AudioDevice.lookup(uid: wing.uid)?.nominalSampleRate, "rate untouched")
    }

    // MARK: Loopback on the virtual Wing Simulator (no physical output)

    /// Wing Simulator loops output N → input N. Needs Microphone permission for the test process's
    /// responsible app (without it the HAL delivers silent input, which this test reports as a skip).
    func testLoopbackOnVirtualDeviceIsSampleAccurate() throws {
        guard let wing = TestEnv.loopbackDevice() else { throw XCTSkip("Wing Simulator not installed") }
        let sr = wing.nominalSampleRate
        var signal = [Float](repeating: 0, count: Int(sr * 0.25))
        let clicks = [1000, 5000, 9000]
        for c in clicks { signal[c] = 1.0 }
        let session = PlayRecordSession(.init(
            outputDeviceUID: wing.uid, outputChannels: [2, 3],
            inputDeviceUID: wing.uid, inputChannels: [2, 3, 4],
            sampleRate: sr, maxOutputGainDB: -20, tailSeconds: 0.1))
        let result = try session.run(signal: signal)
        let expectedPeak = Float(pow(10.0, -20.0 / 20.0))
        XCTAssertEqual(result.appliedGainDB, -20, accuracy: 1e-4)
        XCTAssertEqual(result.recording.count, 3)
        XCTAssertEqual(result.recording[0].count, signal.count + Int(sr * 0.1))
        XCTAssertFalse(result.usedPrivateAggregate)
        let rec = result.recording[0]
        let peak = rec.map(abs).max() ?? 0
        if peak == 0 {
            throw XCTSkip("Recorded pure silence: input is likely blocked by Microphone (TCC) permission for this process")
        }
        // Delay = position of first click in recording minus its position in the signal.
        let firstIdx = try XCTUnwrap(rec.firstIndex { abs($0) > expectedPeak / 2 })
        let delay = firstIdx - clicks[0]
        print("Wing loopback: delay=\(delay) frames, reported round trip=\(result.reportedRoundTripFrames), "
              + "out=\(result.outputLatency) in=\(result.inputLatency) cycles=\(result.ioCycles) "
              + "overloads=\(result.overloadCount) discontinuities=\(result.discontinuityCount)")
        XCTAssertGreaterThanOrEqual(delay, 0)
        // Every click appears with the same delay and the guarded amplitude, on both driven channels.
        for row in result.recording[0...1] {
            for c in clicks {
                XCTAssertEqual(row[c + delay], expectedPeak, accuracy: 1e-4, "click at \(c)")
            }
            XCTAssertEqual(row.filter { abs($0) > 1e-6 }.count, clicks.count, "nothing but the clicks")
        }
        // Undriven channel 4 stays silent.
        XCTAssertEqual(result.recording[2].map(abs).max() ?? 1, 0)
        XCTAssertTrue(result.isClean)
    }

    /// Two different virtual devices (Wing → X32): exercises the private, drift-compensated aggregate.
    /// Two virtual devices don't share a signal path, so only alignment-independent properties are checked.
    func testTwoDeviceRunUsesPrivateAggregateAndRestoresState() throws {
        guard let wing = TestEnv.loopbackDevice(),
              let x32 = try AudioDevice.all().first(where: { $0.name == "X32 Simulator" && $0.isVirtual }) else {
            throw XCTSkip("Wing/X32 simulators not installed")
        }
        try XCTSkipIf(wing.nominalSampleRate != x32.nominalSampleRate, "simulators run at different rates")
        let countBefore = try AudioDevice.all().count
        let defaultsBefore = (AudioDevice.defaultOutput()?.uid, AudioDevice.defaultInput()?.uid)
        let session = PlayRecordSession(.init(
            outputDeviceUID: wing.uid, outputChannels: [0], inputDeviceUID: x32.uid, inputChannels: [0, 1],
            sampleRate: wing.nominalSampleRate, maxOutputGainDB: -40, tailSeconds: 0.05))
        let result = try session.run(signal: [Float](repeating: 0.5, count: 4800))
        XCTAssertTrue(result.usedPrivateAggregate)
        XCTAssertEqual(result.recording.count, 2)
        XCTAssertEqual(result.recording[0].count, 4800 + Int(wing.nominalSampleRate * 0.05))
        XCTAssertEqual(result.appliedGainDB, -40 + 6.0206, accuracy: 1e-3)
        XCTAssertEqual(AudioDevice.defaultOutput()?.uid, defaultsBefore.0)
        XCTAssertEqual(AudioDevice.defaultInput()?.uid, defaultsBefore.1)
        let deadline = Date().addingTimeInterval(2)
        while (try AudioDevice.all().count) != countBefore && Date() < deadline { usleep(20_000) }
        XCTAssertEqual(try AudioDevice.all().count, countBefore, "private aggregate must be destroyed")
    }

    // MARK: Real hardware (opt-in)

    /// Plays at the conservative −40 dBFS ceiling on the default output and records the default input.
    /// AUDIBLE. Runs only with MP_HW_TESTS=1.
    func testHardwarePlayRecordOnDefaults() throws {
        try XCTSkipUnless(TestEnv.hardwareTestsEnabled, "Set MP_HW_TESTS=1 to run audible hardware tests")
        let out = try XCTUnwrap(AudioDevice.defaultOutput())
        let input = try XCTUnwrap(AudioDevice.defaultInput())
        try XCTSkipIf(out.nominalSampleRate != input.nominalSampleRate, "default devices at different rates")
        let sr = out.nominalSampleRate
        let signal = (0..<Int(sr)).map { Float(sin(2 * Double.pi * 1000 * Double($0) / sr)) }
        let result = try PlayRecordSession(.init(
            outputDeviceUID: out.uid, outputChannels: [0], inputDeviceUID: input.uid, inputChannels: [0],
            sampleRate: sr, maxOutputGainDB: PlayRecordSession.conservativeMaxOutputGainDB,
            allowPhysicalOutput: true)).run(signal: signal)
        XCTAssertEqual(result.recording[0].count, signal.count + Int(sr * 0.5))
        print("HW run: overloads=\(result.overloadCount) discontinuities=\(result.discontinuityCount) "
              + "reportedRoundTrip=\(result.reportedRoundTripFrames)")
    }
}

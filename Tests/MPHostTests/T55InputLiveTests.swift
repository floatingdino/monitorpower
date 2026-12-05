import Foundation
import MPAudio
import MPEngine
@testable import MPHost
import XCTest

/// T55: the app's whole input-effects host path (``InputFXSession`` with the live environment, exactly as
/// `LiveInputFXHost` drives it) on the inaudible simulators and, when the driver is installed, into the hidden
/// Mic Feed → "MonitorPower Mic". Nothing is ever played on a physical output.
final class T55InputLiveTests: XCTestCase {

    private func sine(_ rate: Double) -> [Float] {
        let n = Int(rate)
        var sig = [Float](repeating: 0, count: n)
        for i in Int(0.2 * rate)..<Int(0.8 * rate) { sig[i] = Float(sin(2 * Double.pi * 1_000 * Double(i) / rate)) }
        return sig
    }

    /// Session (live environment) on the Wing: strip in 0 → monitor route Wing out 1 (loops to Wing in 1).
    func testSessionOnWingMonitorRoute() throws {
        guard let wing = HostTestEnv.wing() else { throw XCTSkip("Wing Simulator not installed") }
        let rate = wing.nominalSampleRate
        let s = InputFXSession(inputDeviceUID: wing.uid, options: .init(allowPhysicalOutput: false, loadingPolicy: .inProcess))
        defer { s.stop() }
        let strip = InputStrip(layout: .mono(channel: 0), gainDB: -6,
                               routes: [InputStripRoute(destination: .monitor(deviceUID: wing.uid, channels: [1]))])
        let issues = s.apply(InputDeviceStrips(deviceUID: wing.uid, deviceName: wing.name, channelCount: wing.inputChannels, strips: [strip]))
        XCTAssertEqual(issues, [])
        XCTAssertTrue(s.isRunning)
        usleep(200_000)
        let rec = try PlayRecordSession(.init(outputDeviceUID: wing.uid, outputChannels: [0], inputDeviceUID: wing.uid,
                                              inputChannels: [0, 1], sampleRate: rate, maxOutputGainDB: -20, tailSeconds: 0.2)).run(signal: sine(rate))
        let direct = rec.recording[0], through = rec.recording[1]
        if Sig.peak(direct[...]) == 0 { throw XCTSkip("silent input: Microphone permission likely missing for the test process") }
        let w = Int(0.4 * rate)..<Int(0.7 * rate)
        let gain = Sig.db(Sig.toneAmplitude(through[w], f: 1_000, rate: rate) / Sig.toneAmplitude(direct[w], f: 1_000, rate: rate))
        print(String(format: "[T55] session Wing in0 → trim −6 → Wing out1: %.3f dB", gain))
        XCTAssertEqual(gain, -6, accuracy: 0.1)
        let inMeter = try XCTUnwrap(s.inputMeters(stripID: strip.id))
        XCTAssertGreaterThan(inMeter[0].peakDB, -40, "input meter (pre-FX) sees the signal")
    }

    /// Session on the Wing → the driver's processed-mic route (hidden Mic Feed), recorded back from "MonitorPower Mic".
    func testSessionOnWingProcessedMicRoute() throws {
        guard let wing = HostTestEnv.wing() else { throw XCTSkip("Wing Simulator not installed") }
        guard let mic = MonitorPowerVirtualDevice.device(.mic), MonitorPowerVirtualDevice.device(.micFeed) != nil else {
            throw XCTSkip("MonitorPower driver not installed")
        }
        let rate = wing.nominalSampleRate
        guard abs(mic.nominalSampleRate - rate) < 0.5 else { throw XCTSkip("MonitorPower Mic at \(mic.nominalSampleRate) Hz, Wing at \(rate) Hz") }
        let s = InputFXSession(inputDeviceUID: wing.uid, options: .init(allowPhysicalOutput: false, loadingPolicy: .inProcess))
        defer { s.stop() }
        let strip = InputStrip(layout: .mono(channel: 0), gainDB: -6, routes: [InputStripRoute(destination: .processedMic)])
        let issues = s.apply(InputDeviceStrips(deviceUID: wing.uid, deviceName: wing.name, channelCount: wing.inputChannels, strips: [strip]))
        XCTAssertEqual(issues, [], "\(issues)")
        XCTAssertEqual(s.engineStates[MonitorPowerVirtualDevice.micFeedUID], .running)
        usleep(200_000)
        // Play on Wing out 0 (→ Wing in 0 → strip → Mic Feed → MonitorPower Mic), record MonitorPower Mic.
        let rec = try PlayRecordSession(.init(outputDeviceUID: wing.uid, outputChannels: [0], inputDeviceUID: mic.uid,
                                              inputChannels: [0, 1], sampleRate: rate, maxOutputGainDB: -20, tailSeconds: 0.3)).run(signal: sine(rate))
        let l = rec.recording[0], r = rec.recording[1]
        let w = Int(0.45 * rate)..<Int(0.75 * rate)
        let al = Sig.toneAmplitude(l[w], f: 1_000, rate: rate), ar = Sig.toneAmplitude(r[w], f: 1_000, rate: rate)
        print(String(format: "[T55] Wing in0 → trim −6 → Mic Feed → MonitorPower Mic: L %.2f dB R %.2f dB (expected %.2f)",
                     Sig.db(al), Sig.db(ar), Sig.db(0.1 * 0.5)))
        if al == 0, ar == 0, Sig.peak(l[...]) == 0 { throw XCTSkip("silent input from MonitorPower Mic: Microphone permission likely missing") }
        XCTAssertEqual(Sig.db(al), Sig.db(0.1 * 0.5), accuracy: 0.5)
        XCTAssertEqual(Sig.db(ar), Sig.db(0.1 * 0.5), accuracy: 0.5)
    }

    /// Regression (T55): an input at another rate than "MonitorPower Mic" was a hard `sampleRateMismatch`; the
    /// driver's own Mic Feed now follows the input's rate. Reproduced by parking the feed at 44.1 kHz with the Wing at 48.
    func testMicFeedFollowsTheInputRate() throws {
        guard let wing = HostTestEnv.wing() else { throw XCTSkip("Wing Simulator not installed") }
        guard let feed = MonitorPowerVirtualDevice.device(.micFeed) else { throw XCTSkip("MonitorPower driver not installed") }
        let original = feed.nominalSampleRate
        let other: Double = abs(wing.nominalSampleRate - 44_100) < 0.5 ? 48_000 : 44_100
        InputFXEngine.setNominalSampleRate(feed.id, other)
        defer { if let f = MonitorPowerVirtualDevice.device(.micFeed) { InputFXEngine.setNominalSampleRate(f.id, original) } }
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline, let f = MonitorPowerVirtualDevice.device(.micFeed), abs(f.nominalSampleRate - other) > 0.5 { usleep(10_000) }
        guard let parked = MonitorPowerVirtualDevice.device(.micFeed), abs(parked.nominalSampleRate - other) < 0.5 else {
            throw XCTSkip("the driver did not accept \(other) Hz")
        }
        let s = InputFXSession(inputDeviceUID: wing.uid, options: .init(loadingPolicy: .inProcess))
        defer { s.stop() }
        let strip = InputStrip(layout: .mono(channel: 0), routes: [InputStripRoute(destination: .processedMic)])
        let issues = s.apply(InputDeviceStrips(deviceUID: wing.uid, deviceName: wing.name, channelCount: wing.inputChannels, strips: [strip]))
        XCTAssertEqual(issues, [], "was: Input runs at 48000.0 Hz and output at 44100.0 Hz")
        XCTAssertEqual(s.engineStates[MonitorPowerVirtualDevice.micFeedUID], .running)
        XCTAssertEqual(MonitorPowerVirtualDevice.device(.micFeed)?.nominalSampleRate ?? 0, wing.nominalSampleRate, accuracy: 0.5)
        XCTAssertEqual(MonitorPowerVirtualDevice.device(.mic)?.nominalSampleRate ?? 0, wing.nominalSampleRate, accuracy: 0.5,
                       "the visible MonitorPower Mic follows its feed")
    }

    /// Session X32 in 0 → Wing out 1 (two devices → private aggregate).
    func testSessionAcrossTwoDevices() throws {
        guard let wing = HostTestEnv.wing(), let x32 = HostTestEnv.x32() else { throw XCTSkip("simulators not installed") }
        guard abs(wing.nominalSampleRate - x32.nominalSampleRate) < 0.5 else { throw XCTSkip("simulator rates differ") }
        let rate = wing.nominalSampleRate
        let s = InputFXSession(inputDeviceUID: x32.uid, options: .init(allowPhysicalOutput: false, loadingPolicy: .inProcess))
        defer { s.stop() }
        let strip = InputStrip(layout: .mono(channel: 0), routes: [InputStripRoute(destination: .monitor(deviceUID: wing.uid, channels: [1]))])
        XCTAssertEqual(s.apply(InputDeviceStrips(deviceUID: x32.uid, deviceName: x32.name, channelCount: x32.inputChannels, strips: [strip])), [])
        usleep(300_000)
        let rec = try PlayRecordSession(.init(outputDeviceUID: x32.uid, outputChannels: [0], inputDeviceUID: wing.uid,
                                              inputChannels: [1], sampleRate: rate, maxOutputGainDB: -20, tailSeconds: 0.3)).run(signal: sine(rate))
        let w = Int(0.45 * rate)..<Int(0.75 * rate)
        let a = Sig.toneAmplitude(rec.recording[0][w], f: 1_000, rate: rate)
        print(String(format: "[T55] X32 in0 → Wing out1: %.2f dB", Sig.db(a)))
        XCTAssertEqual(Sig.db(a), Sig.db(0.1), accuracy: 0.5)
    }
}

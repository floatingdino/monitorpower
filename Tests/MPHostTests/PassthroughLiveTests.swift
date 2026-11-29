import Foundation
import MPAudio
import MPEngine
@testable import MPHost
import XCTest

/// Passthrough engine on the virtual Wing / X32 simulators only (output N loops to input N, 128-frame delay).
/// Nothing here ever opens a physical output; every live test skips cleanly when the simulators are absent or the
/// test process gets silent input (Microphone permission).
final class PassthroughLiveTests: XCTestCase {

    // MARK: Validation (no I/O)

    func testRefusesPhysicalOutputWithoutOpeningIt() throws {
        guard let physical = try AudioDevice.outputs().first(where: { !$0.isVirtual && !$0.isAggregate && !$0.isHidden }) else {
            throw XCTSkip("no physical output")
        }
        let input = HostTestEnv.wing()?.uid ?? physical.uid
        let e = PassthroughEngine(configuration: .init(inputDeviceUID: input, inputChannels: [0],
                                                       outputDeviceUID: physical.uid, outputChannels: [0]))
        XCTAssertThrowsError(try e.start()) { err in
            guard case .outputRefused(let uid, _) = err as? PassthroughError else { return XCTFail("\(err)") }
            XCTAssertEqual(uid, physical.uid)
        }
        XCTAssertEqual(e.status.cycles, 0)
        if case .failed = e.state {} else { XCTFail("state \(e.state)") }
    }

    func testMissingMicFeedIsReportedNotRequired() throws {
        guard let wing = HostTestEnv.wing() else { throw XCTSkip("Wing Simulator not installed") }
        if AudioDevice.lookup(uid: MonitorPowerVirtualDevice.micFeedUID) != nil { throw XCTSkip("driver installed; covered by the manual script") }
        let e = PassthroughEngine(configuration: .init(inputDeviceUID: wing.uid, inputChannels: [0],
                                                       outputDeviceUID: MonitorPowerVirtualDevice.micFeedUID, outputChannels: [0, 1]))
        XCTAssertThrowsError(try e.start()) {
            XCTAssertEqual($0 as? PassthroughError, .deviceNotFound(uid: MonitorPowerVirtualDevice.micFeedUID))
        }
    }

    func testRejectsBadChannelsAndConfig() throws {
        guard let wing = HostTestEnv.wing() else { throw XCTSkip("Wing Simulator not installed") }
        let bad = PassthroughEngine(configuration: .init(inputDeviceUID: wing.uid, inputChannels: [wing.inputChannels],
                                                         outputDeviceUID: wing.uid, outputChannels: [0]))
        XCTAssertThrowsError(try bad.start()) {
            guard case .invalidChannel = $0 as? PassthroughError else { return XCTFail("\($0)") }
        }
        let empty = PassthroughEngine(configuration: .init(inputDeviceUID: wing.uid, inputChannels: [],
                                                           outputDeviceUID: wing.uid, outputChannels: [0]))
        XCTAssertThrowsError(try empty.start())
        let vetoed = PassthroughEngine(configuration: .init(inputDeviceUID: wing.uid, inputChannels: [0],
                                                            outputDeviceUID: wing.uid, outputChannels: [1],
                                                            outputPolicy: { _ in "test veto" }))
        XCTAssertThrowsError(try vetoed.start()) {
            XCTAssertEqual($0 as? PassthroughError, .outputRefused(uid: wing.uid, reason: "test veto"))
        }
    }

    // MARK: Live loopback

    /// Signal: a click at 0.05 s, then a 1 kHz sine 0.2–0.8 s (−20 dBFS after PlayRecordSession's ceiling).
    private func testSignal(rate: Double) -> (signal: [Float], click: Int, sine: Range<Int>) {
        let n = Int(rate)
        var s = [Float](repeating: 0, count: n)
        let click = Int(0.05 * rate)
        s[click] = 1
        let a = Int(0.2 * rate), b = Int(0.8 * rate)
        for i in a..<b { s[i] = Float(sin(2 * Double.pi * 1_000 * Double(i - a) / rate)) }
        return (s, click, a..<b)
    }

    func testSameDevicePassthroughOnWingAppliesChainAndGain() throws {
        guard let wing = HostTestEnv.wing() else { throw XCTSkip("Wing Simulator not installed") }
        let rate = wing.nominalSampleRate
        let chain = PluginChain(format: InsertFormat(sampleRate: rate, channelCount: 1), maxFrames: 1024, loadingPolicy: .inProcess)
        try chain.addPluginSync(.Apple.nBandEQ).configurePeak(frequency: 1_000, gainDB: 6, bandwidthOctaves: 1)
        // Wing in 0 → chain (+6 dB @ 1 kHz) → −6 dB → Wing out 1 (loops to Wing in 1).
        let engine = PassthroughEngine(configuration: .init(inputDeviceUID: wing.uid, inputChannels: [0],
                                                            outputDeviceUID: wing.uid, outputChannels: [1],
                                                            ioBufferFrames: 128, gainDB: -6), inserts: [chain])
        try engine.start()
        defer { engine.stop() }
        XCTAssertEqual(engine.state, .running)
        usleep(200_000)
        let (signal, click, sine) = testSignal(rate: rate)
        let rec = try PlayRecordSession(.init(outputDeviceUID: wing.uid, outputChannels: [0], inputDeviceUID: wing.uid,
                                              inputChannels: [0, 1], sampleRate: rate, maxOutputGainDB: -20,
                                              tailSeconds: 0.2)).run(signal: signal)
        let direct = rec.recording[0], through = rec.recording[1]
        if Sig.peak(direct[...]) == 0 { throw XCTSkip("silent input: Microphone permission likely missing for the test process") }
        let st = engine.status
        let loop = Sig.bestLag(Array(signal[0..<Int(0.15 * rate)]), Array(direct[0..<Int(0.15 * rate) + 4096]), maxLag: 4096)
        let lag = Sig.bestLag(Array(direct[0..<Int(0.15 * rate) + 2048]), Array(through[0..<Int(0.15 * rate) + 2048]), maxLag: 2048)
        let mid = (sine.lowerBound + 12_000 + lag + loop)..<(sine.upperBound - 2_000 + loop)
        let refAmp = Sig.toneAmplitude(direct[(sine.lowerBound + 12_000 + loop)..<(sine.upperBound - 2_000 + loop)], f: 1_000, rate: rate)
        let gainDB = Sig.db(Sig.toneAmplitude(through[mid], f: 1_000, rate: rate) / refAmp)
        let lat = try XCTUnwrap(st.latency)
        print("[passthrough] Wing same-device: loop \(loop) fr; passthrough adds \(lag) fr (\(String(format: "%.2f", Double(lag) / rate * 1000)) ms) "
              + "at buffer \(lat.bufferFrames); ioDelta \(lat.ioDeltaFrames), HAL dev in/out \(lat.inputDeviceFrames)/\(lat.outputDeviceFrames), "
              + "insert \(lat.insertFrames); 1 kHz gain \(String(format: "%.3f", gainDB)) dB (expected 0); cycles \(st.cycles), "
              + "load \(String(format: "%.3f", st.callbackLoad)) peak \(String(format: "%.3f", st.peakCallbackLoad)), late \(st.lateCycles)")
        XCTAssertEqual(gainDB, 0, accuracy: 0.1)
        XCTAssertGreaterThan(lag, 0)
        XCTAssertLessThanOrEqual(lag, 3 * max(lat.bufferFrames, 128) + 256, "about one IO buffer + safety offsets")
        XCTAssertEqual(st.lateCycles, 0)
        let levels = engine.outputMeters.read()
        XCTAssertGreaterThan(levels[0].peakDB, -60)
        // Mute: silence on the loop within the ramp.
        engine.isMuted = true
        usleep(100_000)
        let rec2 = try PlayRecordSession(.init(outputDeviceUID: wing.uid, outputChannels: [0], inputDeviceUID: wing.uid,
                                               inputChannels: [1], sampleRate: rate, maxOutputGainDB: -20,
                                               tailSeconds: 0.1)).run(signal: signal)
        XCTAssertEqual(Sig.peak(rec2.recording[0][...]), 0, "muted passthrough is silent")
        _ = click
    }

    func testCrossDevicePassthroughX32ToWingUsesDriftCompensatedAggregate() throws {
        guard let wing = HostTestEnv.wing(), let x32 = HostTestEnv.x32() else { throw XCTSkip("Wing/X32 Simulator not installed") }
        guard abs(wing.nominalSampleRate - x32.nominalSampleRate) < 0.5 else { throw XCTSkip("simulators run at different rates") }
        let rate = wing.nominalSampleRate
        // X32 in 0 → (gain −6 dB) → Wing out 2.
        let engine = PassthroughEngine(configuration: .init(inputDeviceUID: x32.uid, inputChannels: [0],
                                                            outputDeviceUID: wing.uid, outputChannels: [2],
                                                            ioBufferFrames: 128, gainDB: -6))
        try engine.start()
        defer { engine.stop() }
        XCTAssertTrue(engine.status.usesAggregate)
        usleep(300_000)
        // Play on X32 out 0 (→ X32 in 0), record Wing in 2 (← Wing out 2).
        let (signal, click, sine) = testSignal(rate: rate)
        let rec = try PlayRecordSession(.init(outputDeviceUID: x32.uid, outputChannels: [0], inputDeviceUID: wing.uid,
                                              inputChannels: [2], sampleRate: rate, maxOutputGainDB: -20,
                                              tailSeconds: 0.3)).run(signal: signal)
        let y = rec.recording[0]
        if Sig.peak(y[...]) == 0 { throw XCTSkip("silent input: Microphone permission likely missing, or the loop did not run") }
        // The drift-compensating resampler smears the one-sample click, so locate it as the largest sample before
        // the sine can arrive (cross-correlation over the window would lock onto the sine instead).
        let early = y[0..<sine.lowerBound]
        let pk = early.indices.max { abs(early[$0]) < abs(early[$1]) }!
        let lag = pk - click
        let amp = Sig.toneAmplitude(y[(sine.lowerBound + 9_600 + lag)..<(sine.upperBound - 2_000 + lag)], f: 1_000, rate: rate)
        let gain = Sig.db(amp / 0.1)
        let st = engine.status
        print("[passthrough] X32→Wing aggregate: end-to-end lag \(lag) fr (\(String(format: "%.2f", Double(lag) / rate * 1000)) ms, "
              + "incl. both simulator loops + the measurement session's own aggregate); gain \(String(format: "%.3f", gain)) dB (expected −6); "
              + "latency \(String(describing: st.latency)); cycles \(st.cycles)")
        XCTAssertEqual(gain, -6, accuracy: 0.2)
        XCTAssertGreaterThan(lag, 0)
        XCTAssertLessThan(lag, Int(0.1 * rate))
        _ = click
    }

    func testStopIsCleanAndRestartable() throws {
        guard let wing = HostTestEnv.wing() else { throw XCTSkip("Wing Simulator not installed") }
        let e = PassthroughEngine(configuration: .init(inputDeviceUID: wing.uid, inputChannels: [5],
                                                       outputDeviceUID: wing.uid, outputChannels: [6]))
        for _ in 0..<3 {
            try e.start()
            XCTAssertEqual(e.state, .running)
            usleep(50_000)
            XCTAssertGreaterThan(e.status.cycles, 0)
            e.stop()
            XCTAssertEqual(e.state, .idle)
        }
        e.stop()   // idempotent
    }

    func testDeviceEventsRebuildAndWait() throws {
        guard let wing = HostTestEnv.wing() else { throw XCTSkip("Wing Simulator not installed") }
        let events = FakeDeviceEvents()
        let e = PassthroughEngine(configuration: .init(inputDeviceUID: wing.uid, inputChannels: [5], outputDeviceUID: wing.uid,
                                                       outputChannels: [6], restartDelay: 0.05), events: events)
        try e.start()
        defer { e.stop() }
        let before = e.status.cycles
        // A (fake) rate-change notification on the device → teardown + rebuild at the device's current rate.
        events.fire(.sampleRateChanged(uid: wing.uid, rate: wing.nominalSampleRate))
        usleep(400_000)
        XCTAssertEqual(e.state, .running)
        XCTAssertLessThan(e.status.cycles, before + 1_000_000)
        XCTAssertGreaterThan(e.status.cycles, 0, "rebuilt session is cycling")
        // Unrelated device: ignored.
        events.fire(.sampleRateChanged(uid: "other", rate: 44_100))
        usleep(50_000)
        XCTAssertEqual(e.state, .running)
    }
}

/// Test double for device events.
final class FakeDeviceEvents: DeviceEventSource, @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [UUID: @Sendable (AudioDeviceEvent) -> Void] = [:]
    @discardableResult
    func addHandler(_ handler: @escaping @Sendable (AudioDeviceEvent) -> Void) -> UUID {
        let t = UUID(); lock.withLock { handlers[t] = handler }; return t
    }
    func removeHandler(_ token: UUID) { _ = lock.withLock { handlers.removeValue(forKey: token) } }
    var handlerCount: Int { lock.withLock { handlers.count } }
    func fire(_ e: AudioDeviceEvent) { for h in lock.withLock({ Array(handlers.values) }) { h(e) } }
}

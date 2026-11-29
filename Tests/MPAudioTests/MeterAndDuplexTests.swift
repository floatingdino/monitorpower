import CoreAudio
import XCTest
@testable import MPAudio

/// T22: input level meter + duplex IO helper. Live parts run only on the virtual Wing/X32 simulators.
final class MeterAndDuplexTests: XCTestCase {

    static func wing() -> AudioDevice? { AudioDevice.lookup(uid: "WingSimulator_Device_UID") ?? TestEnv.loopbackDevice() }
    static func x32() -> AudioDevice? { AudioDevice.lookup(uid: "X32Simulator_Device_UID") }

    // MARK: Offline math

    func testMeterMathPeakRMSAndClip() {
        let m = InputLevelMeter(deviceUID: "none", channels: [0, 1])
        let n = 48_000
        let sine = (0..<n).map { Float(0.5 * sin(2 * Double.pi * 997 * Double($0) / 48_000)) }
        let hot = [Float](repeating: 1.0, count: 256)
        for k in 0..<(n / 480) {     // 1 s in 10 ms blocks
            m.feedForTesting([Array(sine[(k * 480)..<((k + 1) * 480)]), k == 50 ? hot : [Float](repeating: 0, count: 480)],
                             sampleRate: 48_000)
        }
        let r = m.read()
        XCTAssertEqual(r[0].peakDBFS, 20 * log10(0.5), accuracy: 0.01)
        XCTAssertEqual(r[0].rmsDBFS, 20 * log10(0.5) - 3.0103, accuracy: 0.25)   // 1 s of a 300 ms average
        XCTAssertFalse(r[0].clipped)
        XCTAssertTrue(r[1].clipped)
        XCTAssertEqual(r[1].peakDBFS, 0, accuracy: 1e-6)
        // Peak-hold and clip reset on read; RMS keeps decaying.
        let again = m.read()
        XCTAssertEqual(again[0].peakDBFS, InputLevelMeter.floorDB)
        XCTAssertFalse(again[1].clipped)
        XCTAssertEqual(InputLevelMeter.dbfs(0), InputLevelMeter.floorDB)
    }

    func testMeterRefusesMissingDeviceAndBadChannels() throws {
        XCTAssertThrowsError(try InputLevelMeter(deviceUID: "no.such.device", channels: [0]).start()) {
            XCTAssertEqual($0 as? MPAudioError, .deviceNotFound(uid: "no.such.device"))
        }
        XCTAssertThrowsError(try InputLevelMeter(deviceUID: "x", channels: []).start())
        guard let wing = Self.wing() else { throw XCTSkip("Wing Simulator not installed") }
        XCTAssertThrowsError(try InputLevelMeter(deviceUID: wing.uid, channels: [wing.inputChannels]).start()) {
            XCTAssertEqual($0 as? MPAudioError, .invalidChannel(deviceUID: wing.uid, channel: wing.inputChannels, available: wing.inputChannels))
        }
    }

    func testAudioDeviceMemberwiseInitForFakes() {
        let d = AudioDevice(uid: "fake", name: "Fake Interface", transportType: .usb, inputChannels: 2, outputChannels: 4,
                            outputDataSourceName: "Headphones")
        XCTAssertEqual(d.outputChannels, 4)
        XCTAssertFalse(d.isVirtual)
        XCTAssertEqual(d.outputDataSourceName, "Headphones")
        XCTAssertNil(d.hogModeOwnerPID)
        XCTAssertEqual(d.preferredStereoChannels, [0, 1])
    }

    // MARK: Live on the Wing Simulator (virtual loop: output N → input N, no physical output)

    /// A duplex session on the Wing writes a −12 dBFS sine to output channel `ch`; an independent meter on Wing input
    /// `ch` reads it, and a neighbouring silent channel reads the floor.
    func testDuplexSessionAndMeterOnWingLoop() throws {
        guard let wing = Self.wing() else { throw XCTSkip("Wing Simulator not installed") }
        guard wing.outputChannels > 6, wing.inputChannels > 6 else { throw XCTSkip("Wing has too few channels") }
        let ch = 5
        let session = try DuplexIOSession(input: wing, output: wing, ioBufferFrames: 256)
        XCTAssertFalse(session.usesAggregate)
        XCTAssertEqual(session.inputChannelOffset, 0)
        XCTAssertGreaterThan(session.sampleRate, 0)
        let phase = UnsafeMutablePointer<Double>.allocate(capacity: 1); phase.initialize(to: 0)
        defer { phase.deallocate() }
        let rate = session.sampleRate
        try session.start { _, _, out, _ in
            let list = UnsafeMutableAudioBufferListPointer(out)
            var remaining = ch
            var frames = 0
            for b in list {
                if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) }
                if frames == 0, b.mNumberChannels > 0 { frames = Int(b.mDataByteSize) / (4 * Int(b.mNumberChannels)) }
            }
            for b in list {
                let n = Int(b.mNumberChannels)
                if remaining < n, let d = b.mData?.assumingMemoryBound(to: Float.self) {
                    for i in 0..<frames {
                        d[i * n + remaining] = Float(0.25 * sin(phase.pointee))
                        phase.pointee += 2 * Double.pi * 1_000 / rate
                    }
                    break
                }
                remaining -= n
            }
        }
        defer { session.invalidate() }
        let meter = InputLevelMeter(deviceUID: wing.uid, channels: [ch, ch + 1])
        do { try meter.start() } catch MPAudioError.timeout(let s) { throw XCTSkip("no input cycles (microphone permission?): \(s)") }
        defer { meter.stop() }
        XCTAssertTrue(meter.isRunning)
        usleep(600_000)
        _ = meter.read()
        usleep(400_000)
        let r = meter.read()
        print("[meter] Wing ch\(ch): peak \(r[0].peakDBFS) dBFS, rms \(r[0].rmsDBFS); ch\(ch + 1): \(r[1].peakDBFS); cycles \(meter.cycles)")
        if r[0].peakDBFS < -100 { throw XCTSkip("Wing input silent (microphone permission not granted to the test host?)") }
        XCTAssertEqual(r[0].peakDBFS, 20 * log10(0.25), accuracy: 0.1)
        XCTAssertEqual(r[0].rmsDBFS, 20 * log10(0.25) - 3.01, accuracy: 0.3)
        XCTAssertFalse(r[0].clipped)
        XCTAssertLessThan(r[1].peakDBFS, -100)
        meter.stop()
        XCTAssertFalse(meter.isRunning)
    }

    /// Two devices → private aggregate with the output device as clock main; the input device's channels follow
    /// the output device's.
    func testDuplexAggregateAcrossTwoSimulators() throws {
        guard let wing = Self.wing(), let x32 = Self.x32() else { throw XCTSkip("Wing/X32 simulators not installed") }
        guard abs(wing.nominalSampleRate - x32.nominalSampleRate) < 0.5 else { throw XCTSkip("simulators at different rates") }
        let session = try DuplexIOSession(input: x32, output: wing, ioBufferFrames: 256, name: "MonitorPower Test Duplex")
        defer { session.invalidate() }
        XCTAssertTrue(session.usesAggregate)
        XCTAssertEqual(session.inputChannelOffset, wing.inputChannels)
        XCTAssertEqual(session.bufferChannelCounts(input: true).reduce(0, +), wing.inputChannels + x32.inputChannels)
        let cycles = UnsafeMutablePointer<Int>.allocate(capacity: 1); cycles.initialize(to: 0)
        defer { cycles.deallocate() }
        try session.start { _, _, out, _ in
            for b in UnsafeMutableAudioBufferListPointer(out) { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
            cycles.pointee &+= 1
        }
        let deadline = Date().addingTimeInterval(2)
        while cycles.pointee == 0 && Date() < deadline { usleep(5_000) }
        XCTAssertGreaterThan(cycles.pointee, 0)
        XCTAssertTrue(session.isRunning)
        session.stop()
        XCTAssertFalse(session.isRunning)
    }
}

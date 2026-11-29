import CoreAudio
import XCTest
@testable import MPAudio

final class AudioDeviceTests: XCTestCase {
    func testEnumerationReturnsDevicesWithUniqueUIDs() throws {
        let devices = try AudioDevice.all()
        try XCTSkipIf(devices.isEmpty, "No audio devices on this host")
        let uids = devices.map(\.uid)
        XCTAssertEqual(Set(uids).count, uids.count, "UIDs must be unique: \(uids)")
        XCTAssertEqual(Set(devices.map(\.id)).count, devices.count)
        for d in devices {
            XCTAssertFalse(d.uid.isEmpty)
            XCTAssertFalse(d.name.isEmpty)
            XCTAssertGreaterThanOrEqual(d.inputChannels, 0)
            XCTAssertGreaterThanOrEqual(d.outputChannels, 0)
            if d.nominalSampleRate > 0 && !d.availableSampleRates.isEmpty {
                XCTAssertTrue(d.supports(sampleRate: d.nominalSampleRate), "\(d) nominal rate not in available list")
            }
        }
    }

    func testDefaultsExistAndAreFlagged() throws {
        let devices = try AudioDevice.all()
        try XCTSkipIf(devices.isEmpty, "No audio devices on this host")
        let out = try XCTUnwrap(AudioDevice.defaultOutput(), "No default output device")
        XCTAssertTrue(out.hasOutput)
        XCTAssertEqual(devices.filter(\.isDefaultOutput).map(\.uid), [out.uid])
        if let input = AudioDevice.defaultInput() {
            XCTAssertTrue(input.hasInput)
            XCTAssertEqual(devices.filter(\.isDefaultInput).map(\.uid), [input.uid])
        }
        XCTAssertLessThanOrEqual(devices.filter(\.isDefaultSystemOutput).count, 1)
    }

    func testLookupByUIDRoundTrips() throws {
        for d in try AudioDevice.all() {
            let found = try XCTUnwrap(AudioDevice.lookup(uid: d.uid))
            XCTAssertEqual(found.id, d.id)
            XCTAssertEqual(found.name, d.name)
        }
        XCTAssertNil(AudioDevice.lookup(uid: "com.monitorpower.does-not-exist"))
    }

    func testLatencyIsReadableWithoutIO() throws {
        guard let out = AudioDevice.defaultOutput() else { throw XCTSkip("no default output") }
        let lat = out.latency(input: false)
        XCTAssertGreaterThan(lat.bufferFrames, 0)
        XCTAssertGreaterThanOrEqual(lat.total, 0)
    }

    func testTransportMapping() {
        XCTAssertEqual(AudioTransportType(code: kAudioDeviceTransportTypeVirtual), .virtual)
        XCTAssertEqual(AudioTransportType(code: kAudioDeviceTransportTypeUSB), .usb)
        XCTAssertEqual(AudioTransportType(code: 0xDEADBEEF), .unknown)
    }

    func testPrivateAggregateCreateDestroyDoesNotChangeDefaults() throws {
        guard let wing = TestEnv.loopbackDevice() else { throw XCTSkip("Wing Simulator not installed") }
        let before = (AudioDevice.defaultOutput()?.uid, AudioDevice.defaultInput()?.uid)
        let countBefore = try AudioDevice.all().count
        let agg = try PrivateAggregateDevice(name: "MPAudio test", subDeviceUIDs: [wing.uid])
        XCTAssertTrue(agg.waitForChannels(input: wing.inputChannels, output: wing.outputChannels))
        agg.destroy()
        XCTAssertEqual(AudioDevice.defaultOutput()?.uid, before.0)
        XCTAssertEqual(AudioDevice.defaultInput()?.uid, before.1)
        // Device list settles asynchronously; allow a moment.
        let deadline = Date().addingTimeInterval(2)
        while (try AudioDevice.all().count) != countBefore && Date() < deadline { usleep(20_000) }
        XCTAssertEqual(try AudioDevice.all().count, countBefore)
    }
}

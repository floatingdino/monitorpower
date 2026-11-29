import CoreAudio
import XCTest
@testable import MPAudio

final class AudioDeviceMonitorTests: XCTestCase {
    func testAddRemoveHandlerInstallsAndRemovesListeners() {
        let m = AudioDeviceMonitor()
        XCTAssertFalse(m.isRunning)
        XCTAssertEqual(m.installedListenerCount, 0)
        let t1 = m.addHandler { _ in }
        let t2 = m.addHandler { _ in }
        XCTAssertTrue(m.isRunning)
        XCTAssertGreaterThanOrEqual(m.installedListenerCount, 4, "4 system listeners + per-device ones")
        m.removeHandler(t1)
        XCTAssertTrue(m.isRunning)
        m.removeHandler(t2)
        XCTAssertFalse(m.isRunning)
        XCTAssertEqual(m.installedListenerCount, 0)
    }

    func testStreamCancellationRemovesListeners() async throws {
        let m = AudioDeviceMonitor()
        let task = Task { for await _ in m.events() {} }
        // Wait for the stream to register.
        for _ in 0..<100 where !m.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(m.isRunning)
        task.cancel()
        for _ in 0..<100 where m.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(m.isRunning)
        XCTAssertEqual(m.installedListenerCount, 0)
    }

    /// Creating and destroying a private aggregate changes the HAL device list, which must be reported —
    /// a sound-free way to exercise the real notification path.
    func testDeviceListChangeIsDelivered() throws {
        guard let wing = TestEnv.loopbackDevice() else { throw XCTSkip("Wing Simulator not installed") }
        let m = AudioDeviceMonitor()
        let got = expectation(description: "deviceListChanged")
        got.assertForOverFulfill = false
        let token = m.addHandler { if $0 == .deviceListChanged { got.fulfill() } }
        defer { m.removeHandler(token) }
        let agg = try PrivateAggregateDevice(name: "MPAudio monitor test", subDeviceUIDs: [wing.uid])
        wait(for: [got], timeout: 3)
        agg.destroy()
    }

    func testDeinitWhileRunningIsSafe() {
        var m: AudioDeviceMonitor? = AudioDeviceMonitor()
        m?.addHandler { _ in }
        m = nil
        XCTAssertNil(m)
    }
}

import CoreAudio
import XCTest
@testable import MPAudio

/// Simulates the driver side of the presence protocol (Driver/src/Presence.cpp): announce publishes after a short
/// delay, withdraw or TTL expiry removes. No Core Audio involved.
final class FakeDriverTransport: VirtualDriverTransport, @unchecked Sendable {
    enum Mode { case notInstalled, legacy, onDemand(protocolVersion: Int) }

    private let lock = NSLock()
    private let driverQueue = DispatchQueue(label: "fake.driver.presence")
    private var mode: Mode
    private var published: Bool
    private var deadlines: [Int32: Date] = [:]
    private var observers: [UUID: @Sendable () -> Void] = [:]
    private(set) var writes: [[String: Any]] = []
    var publishDelay: TimeInterval = 0.05
    var bundleVersion: String?
    var failWrites = false
    var ignoreAnnounces = false

    init(_ mode: Mode, bundleVersion: String? = nil) {
        self.mode = mode
        self.bundleVersion = bundleVersion
        if case .legacy = mode { published = true } else { published = false }
    }

    var writeCount: Int { lock.withLock { writes.count } }
    var allWrites: [[String: Any]] { lock.withLock { writes } }
    var lastWrite: [String: Any]? { lock.withLock { writes.last } }
    var isPublished: Bool { lock.withLock { published } }
    var observerCount: Int { lock.withLock { observers.count } }

    func pluginObjectID() -> AudioObjectID? {
        lock.withLock { if case .notInstalled = mode { return nil } else { return 77 } }
    }

    func readDriverInfo(plugin: AudioObjectID) -> [String: Any]? {
        lock.withLock {
            guard case let .onDemand(p) = mode else { return nil }
            return ["version": "0.2.0", "protocol": NSNumber(value: p), "published": NSNumber(value: published),
                    "announcers": NSNumber(value: deadlines.count)]
        }
    }

    func writePresence(plugin: AudioObjectID, payload: [String: Any]) throws {
        if failWrites { throw VirtualDevicePresenceError.coreAudio(status: -1) }
        lock.withLock { writes.append(payload) }
        let pid = (payload["pid"] as? NSNumber)?.int32Value ?? 0
        if payload["action"] as? String == "withdraw" {
            schedule { $0.deadlines[pid] = nil }
        } else if !ignoreAnnounces {
            let ttl = (payload["ttl"] as? NSNumber)?.doubleValue ?? 5
            schedule { $0.deadlines[pid] = Date().addingTimeInterval(ttl) }
        }
    }

    /// Driver-side timer: drop expired announcers.
    func expire(now: Date = Date()) {
        lock.lock()
        deadlines = deadlines.filter { $0.value > now }
        let changed = update()
        lock.unlock()
        if changed { notify() }
    }

    private func schedule(_ change: @escaping (FakeDriverTransport) -> Void) {
        // Serial, like the driver's presence queue: changes apply in the order they were written.
        driverQueue.asyncAfter(deadline: .now() + publishDelay) {
            self.lock.lock()
            change(self)
            let changed = self.update()
            self.lock.unlock()
            if changed { self.notify() }
        }
    }

    private func update() -> Bool { // under lock
        guard case .onDemand = mode else { return false }
        let now = !deadlines.isEmpty
        defer { published = now }
        return now != published
    }

    private func notify() {
        let all = lock.withLock { Array(observers.values) }
        all.forEach { $0() }
    }

    func presentUIDs(_ uids: [String]) -> Set<String> {
        lock.withLock { published ? Set(uids.filter(MonitorPowerVirtualDevice.isVirtualDeviceUID)) : [] }
    }

    func installedBundleVersion() -> String? { bundleVersion }

    func observeDeviceListChanges(_ handler: @escaping @Sendable () -> Void) -> VirtualDriverObservation {
        let id = UUID()
        lock.withLock { observers[id] = handler }
        return Obs { [weak self] in self?.lock.withLock { self?.observers[id] = nil } }
    }

    final class Obs: VirtualDriverObservation, @unchecked Sendable {
        let onCancel: () -> Void
        init(_ c: @escaping () -> Void) { onCancel = c }
        func cancel() { onCancel() }
    }
}

final class VirtualDevicePresenceTests: XCTestCase {
    private func config(heartbeat: TimeInterval = 0.05) -> VirtualDevicePresence.Configuration {
        var c = VirtualDevicePresence.Configuration()
        c.heartbeatInterval = heartbeat
        c.appearTimeout = 1
        c.vanishTimeout = 1
        c.preventAppNap = false
        return c
    }

    func testClassification() {
        let none = VirtualDevicePresence.driverInfo(transport: FakeDriverTransport(.notInstalled))
        XCTAssertEqual(none.kind, .notInstalled)
        XCTAssertFalse(none.needsUpdate)
        XCTAssertFalse(none.supportsOnDemandDevices)
        XCTAssertFalse(none.needsCoreAudioRestart)

        let notLoaded = VirtualDevicePresence.driverInfo(transport: FakeDriverTransport(.notInstalled, bundleVersion: "0.2.0"))
        XCTAssertTrue(notLoaded.needsCoreAudioRestart, "bundle on disk but not loaded")

        let legacy = VirtualDevicePresence.driverInfo(transport: FakeDriverTransport(.legacy, bundleVersion: "0.1.0"))
        XCTAssertEqual(legacy.kind, .alwaysVisible)
        XCTAssertTrue(legacy.needsUpdate)
        XCTAssertFalse(legacy.supportsOnDemandDevices)
        XCTAssertEqual(legacy.version, "0.1.0")
        XCTAssertTrue(legacy.devicesPublished)

        let current = VirtualDevicePresence.driverInfo(transport: FakeDriverTransport(.onDemand(protocolVersion: 1),
                                                                                       bundleVersion: "0.2.0"))
        XCTAssertEqual(current.kind, .onDemand)
        XCTAssertEqual(current.version, "0.2.0")
        XCTAssertEqual(current.protocolVersion, 1)
        XCTAssertTrue(current.supportsOnDemandDevices)
        XCTAssertFalse(current.needsUpdate)
        XCTAssertFalse(current.devicesPublished)
        XCTAssertFalse(current.needsCoreAudioRestart)

        let newerOnDisk = VirtualDevicePresence.driverInfo(transport: FakeDriverTransport(.onDemand(protocolVersion: 1),
                                                                                           bundleVersion: "0.3.0"))
        XCTAssertTrue(newerOnDisk.needsCoreAudioRestart)

        let protocol0 = VirtualDevicePresence.driverInfo(transport: FakeDriverTransport(.onDemand(protocolVersion: 0)))
        XCTAssertTrue(protocol0.needsUpdate)
    }

    func testAnnounceNotInstalledThrows() async {
        let p = VirtualDevicePresence(transport: FakeDriverTransport(.notInstalled), configuration: config())
        do {
            try await p.announce()
            XCTFail("expected throw")
        } catch {
            XCTAssertEqual(error as? VirtualDevicePresenceError, .driverNotInstalled)
        }
        XCTAssertFalse(p.isAnnounced)
    }

    func testAnnounceOldDriverReturnsInfoWithoutWriting() async throws {
        let t = FakeDriverTransport(.legacy, bundleVersion: "0.1.0")
        let p = VirtualDevicePresence(transport: t, configuration: config())
        let info = try await p.announce()
        XCTAssertEqual(info.kind, .alwaysVisible)
        XCTAssertTrue(info.needsUpdate)
        XCTAssertEqual(t.writeCount, 0, "never writes to an old driver")
        XCTAssertFalse(p.isAnnounced)
        await p.withdraw()
        XCTAssertEqual(t.writeCount, 0)
    }

    func testAnnounceOldProtocolThrowsNeedsUpdate() async {
        let p = VirtualDevicePresence(transport: FakeDriverTransport(.onDemand(protocolVersion: 0)), configuration: config())
        do {
            try await p.announce()
            XCTFail("expected throw")
        } catch {
            XCTAssertEqual(error as? VirtualDevicePresenceError, .driverNeedsUpdate(version: "0.2.0"))
        }
    }

    func testAnnounceWaitsForDevicesThenWithdraw() async throws {
        let t = FakeDriverTransport(.onDemand(protocolVersion: 1))
        t.publishDelay = 0.15
        let p = VirtualDevicePresence(transport: t, configuration: config(), processID: 4242)
        let start = Date()
        let info = try await p.announce()
        let took = Date().timeIntervalSince(start)
        XCTAssertGreaterThanOrEqual(took, 0.14, "returned only after the devices appeared")
        XCTAssertLessThan(took, 0.9, "woken by the listener / poll, not the timeout")
        XCTAssertTrue(info.devicesPublished)
        XCTAssertEqual(info.announcers, 1)
        XCTAssertTrue(p.isAnnounced)
        XCTAssertEqual(t.presentUIDs(MonitorPowerVirtualDevice.allUIDs).count, 4)
        XCTAssertEqual(t.observerCount, 0, "listener removed after the wait")

        let first = try XCTUnwrap(t.lastWrite)
        XCTAssertEqual(first["action"] as? String, "announce")
        XCTAssertEqual((first["pid"] as? NSNumber)?.int32Value, 4242)
        XCTAssertEqual((first["ttl"] as? NSNumber)?.doubleValue, 5.0)

        await p.withdraw()
        XCTAssertFalse(p.isAnnounced)
        XCTAssertFalse(t.isPublished)
        XCTAssertEqual(t.lastWrite?["action"] as? String, "withdraw")
        XCTAssertEqual((t.lastWrite?["pid"] as? NSNumber)?.int32Value, 4242)
        let writes = t.writeCount
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(t.writeCount, writes, "heartbeat stopped")
        // A second withdraw is a no-op.
        await p.withdraw()
        XCTAssertEqual(t.writeCount, writes)
    }

    func testHeartbeatKeepsDevicesAliveAndCrashLetsThemExpire() async throws {
        let t = FakeDriverTransport(.onDemand(protocolVersion: 1))
        t.publishDelay = 0.01
        var c = config(heartbeat: 0.05)
        c.ttl = 0.2
        let p = VirtualDevicePresence(transport: t, configuration: c)
        try await p.announce()
        for _ in 0..<8 { // 0.4 s = 2 TTLs, driver timer running every 50 ms
            try await Task.sleep(nanoseconds: 50_000_000)
            t.expire()
            XCTAssertTrue(t.isPublished)
        }
        XCTAssertGreaterThanOrEqual(p.heartbeatsSent, 4)
        XCTAssertTrue(t.writeCount >= 5)
        XCTAssertTrue(t.allWrites.allSatisfy { $0["action"] as? String == "announce" })

        // "Crash": no heartbeat reaches the driver any more and no withdraw is sent.
        t.ignoreAnnounces = true
        try await Task.sleep(nanoseconds: 300_000_000)
        t.expire()
        XCTAssertFalse(t.isPublished, "no accepted heartbeat for > ttl: driver withdrew on its own")
        try await p.waitForDevices(present: false, timeout: 0.5)
        p.withdrawImmediately()
    }

    func testWaitForDevicesTimesOut() async {
        let t = FakeDriverTransport(.onDemand(protocolVersion: 1))
        t.ignoreAnnounces = true
        var c = config()
        c.appearTimeout = 0.2
        let p = VirtualDevicePresence(transport: t, configuration: c)
        let start = Date()
        do {
            try await p.announce()
            XCTFail("expected timeout")
        } catch {
            XCTAssertEqual(error as? VirtualDevicePresenceError, .timeout(seconds: 0.2))
        }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.19)
        XCTAssertTrue(p.isAnnounced, "heartbeat keeps going after a timeout; caller decides")
        p.withdrawImmediately()
        XCTAssertFalse(p.isAnnounced)
        XCTAssertEqual(t.lastWrite?["action"] as? String, "withdraw")
    }

    func testWriteFailureSurfaces() async {
        let t = FakeDriverTransport(.onDemand(protocolVersion: 1))
        t.failWrites = true
        let p = VirtualDevicePresence(transport: t, configuration: config())
        do {
            try await p.announce()
            XCTFail("expected throw")
        } catch {
            XCTAssertEqual(error as? VirtualDevicePresenceError, .coreAudio(status: -1))
        }
        XCTAssertFalse(p.isAnnounced)
    }

    func testRepeatedAnnounceAndQuickCycles() async throws {
        let t = FakeDriverTransport(.onDemand(protocolVersion: 1))
        t.publishDelay = 0.01
        let p = VirtualDevicePresence(transport: t, configuration: config())
        try await p.announce()
        try await p.announce() // idempotent: one heartbeat timer, still published
        XCTAssertTrue(t.isPublished)
        for _ in 0..<2 {
            await p.withdraw()
            XCTAssertFalse(t.isPublished)
            try await p.announce()
            XCTAssertTrue(t.isPublished)
        }
        p.withdrawImmediately()
        try await p.waitForDevices(present: false, timeout: 1)
    }

    func testWithdrawImmediatelyWithoutAnnounceDoesNothing() {
        let t = FakeDriverTransport(.onDemand(protocolVersion: 1))
        let p = VirtualDevicePresence(transport: t, configuration: config())
        p.withdrawImmediately()
        XCTAssertEqual(t.writeCount, 0)
    }

    /// The Swift constants must match Driver/src/DeviceConstants.hpp.
    func testConstantsMatchDriverHeader() throws {
        let header = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Driver/src/DeviceConstants.hpp")
        let text = try String(contentsOf: header, encoding: .utf8)
        XCTAssertTrue(text.contains("kPropertyDriverInfo = FourCC(\"MPdi\")"))
        XCTAssertTrue(text.contains("kPropertyPresence = FourCC(\"MPpr\")"))
        XCTAssertTrue(text.contains("kPresenceProtocol = \(VirtualDevicePresence.protocolVersion);"))
        XCTAssertTrue(text.contains("kPresenceDefaultTTL = \(VirtualDevicePresence.Configuration().ttl);"))
        XCTAssertTrue(text.contains("kPresenceHeartbeatSeconds = \(VirtualDevicePresence.Configuration().heartbeatInterval);"))
        XCTAssertTrue(text.contains("kBundleIdentifier = \"\(MonitorPowerVirtualDevice.driverBundleID)\""))
        XCTAssertEqual(VirtualDevicePresence.driverInfoSelector, fourCharCode("MPdi"))
        XCTAssertEqual(VirtualDevicePresence.presenceSelector, fourCharCode("MPpr"))
        for key in ["action", "pid", "ttl", "version", "protocol", "published", "announcers", "announce", "withdraw"] {
            XCTAssertTrue(text.contains("= \"\(key)\";"), key)
        }
        let cmake = try String(contentsOf: header.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("CMakeLists.txt"), encoding: .utf8)
        XCTAssertTrue(cmake.contains("VERSION \(MonitorPowerVirtualDevice.onDemandSinceVersion) LANGUAGES"))
    }

    /// Read-only check against the real HAL (never writes, never announces): classification does not crash and is
    /// consistent with what is installed.
    func testLiveReadOnlyClassification() {
        let info = VirtualDevicePresence.driverInfo(transport: CoreAudioVirtualDriverTransport())
        if info.kind == .notInstalled {
            XCTAssertFalse(MonitorPowerVirtualDevice.isInstalled && info.installedBundleVersion == nil)
        }
        print("live driver: \(info.kind) version=\(info.version ?? "-") installed=\(info.installedBundleVersion ?? "-")")
    }

    private func fourCharCode(_ s: String) -> UInt32 {
        s.utf8.reduce(0) { $0 << 8 | UInt32($1) }
    }
}

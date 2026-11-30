import CoreAudio
import XCTest
@testable import MPAudio

/// T42: coverage classification from synthetic snapshots, plus read-only live checks (no audio I/O, no taps).
final class AudioCoverageTests: XCTestCase {
    typealias P = AudioCoverage.Process
    typealias D = AudioCoverage.Device

    let speakers = D(uid: "spk", name: "Speakers")
    let hdmi = D(uid: "hdmi", name: "Display", transport: .hdmi)
    let multi = D(uid: "multi", name: "Multi-Output Device", transport: .aggregate)

    func snap(_ processes: [P], devices: [D]? = nil, defaultUID: String? = "spk") -> AudioCoverage.Snapshot {
        AudioCoverage.Snapshot(processes: processes, devices: devices ?? [speakers, hdmi], defaultOutputUID: defaultUID)
    }

    func ctx(_ corrected: String? = "spk", scope: AudioCoverage.TapScope = .allProcesses,
             excludedPIDs: Set<pid_t> = [], excludedBundles: Set<String> = [], ignored: Set<pid_t> = [1]) -> AudioCoverage.Context {
        .init(correctedDeviceUID: corrected, tapScope: scope, excludedPIDs: excludedPIDs, excludedBundleIDs: excludedBundles,
              ignoredPIDs: ignored)
    }

    func testAppsOnCorrectedOrDefaultOutputAreCovered() {
        let r = AudioCoverage.classify(snap([
            P(pid: 10, bundleID: "com.apple.Music", outputDeviceUIDs: ["spk"]),
            P(pid: 11, bundleID: "com.example.browser"),                                  // no device list → default
            P(pid: 12, bundleID: "com.example.both", outputDeviceUIDs: ["hdmi", "spk"]),  // includes the corrected one
        ]), context: ctx())
        XCTAssertTrue(r.allCorrected)
        XCTAssertTrue(r.findings.isEmpty)
        XCTAssertEqual(r.playingProcessCount, 3)
    }

    func testOwnProcessesAreNeverListed() {
        var hogged = speakers; hogged.hogModeOwnerPID = 1   // even if "we" hog the device
        let r = AudioCoverage.classify(snap([
            P(pid: 1, bundleID: "com.monitorpower.app", outputDeviceUIDs: ["hdmi"]),
            P(pid: 2, bundleID: "com.monitorpower.helper", outputDeviceUIDs: ["hdmi"]),
        ], devices: [hogged, hdmi]), context: ctx(scope: .correctedDeviceOnly))
        XCTAssertTrue(r.allCorrected, "\(r)")
        XCTAssertEqual(r.playingProcessCount, 0)
    }

    func testProductContextIgnoresCurrentProcess() {
        let me = ProcessInfo.processInfo.processIdentifier
        let r = AudioCoverage.classify(snap([P(pid: me, outputDeviceUIDs: ["hdmi"])]),
                                       context: { var c = AudioCoverage.Context.product(correctedDeviceUID: "spk"); c.tapScope = .correctedDeviceOnly; return c }())
        XCTAssertTrue(r.findings.isEmpty)
    }

    func testHogModeOnCorrectedDevice() {
        var hogged = speakers; hogged.hogModeOwnerPID = 20
        let r = AudioCoverage.classify(snap([
            P(pid: 20, bundleID: "com.example.daw", isRunningOutput: false, outputDeviceUIDs: ["spk"]),  // listed although idle
            P(pid: 21, bundleID: "com.example.browser"),
        ], devices: [hogged, hdmi]), context: ctx())
        XCTAssertEqual(r.uncorrected.map(\.pid), [20])
        XCTAssertEqual(r.uncorrected.first?.reason, .hogMode(deviceUID: "spk", deviceName: "Speakers"))
        XCTAssertEqual(r.deviceProblems, [.correctedDeviceHogged(uid: "spk", name: "Speakers", ownerPID: 20)])
        XCTAssertFalse(r.allCorrected)
    }

    func testHogModeOnOtherDeviceOnlyWhilePlaying() {
        var hogHDMI = hdmi; hogHDMI.hogModeOwnerPID = 30
        let playing = AudioCoverage.classify(snap([P(pid: 30, outputDeviceUIDs: ["hdmi"])], devices: [speakers, hogHDMI]),
                                             context: ctx())
        XCTAssertEqual(playing.uncorrected.first?.reason, .hogMode(deviceUID: "hdmi", deviceName: "Display"))
        XCTAssertTrue(playing.deviceProblems.isEmpty)
        let idle = AudioCoverage.classify(snap([P(pid: 30, isRunningOutput: false)], devices: [speakers, hogHDMI]),
                                          context: ctx())
        XCTAssertTrue(idle.allCorrected)
    }

    func testHogOwnerMissingFromProcessListIsStillListed() {
        var hogged = speakers; hogged.hogModeOwnerPID = 40
        let r = AudioCoverage.classify(snap([], devices: [hogged]), context: ctx())
        XCTAssertEqual(r.uncorrected.map(\.pid), [40])
        XCTAssertEqual(r.uncorrected.first?.bundleID, "")
    }

    func testOtherDeviceDependsOnTapScope() {
        let s = snap([P(pid: 50, bundleID: "com.example.chat", outputDeviceUIDs: ["hdmi"])])
        let limited = AudioCoverage.classify(s, context: ctx(scope: .correctedDeviceOnly))
        XCTAssertEqual(limited.uncorrected.first?.reason, .otherDevice(deviceUID: "hdmi", deviceName: "Display"))
        let global = AudioCoverage.classify(s, context: ctx(scope: .allProcesses))
        XCTAssertTrue(global.uncorrected.isEmpty)
        XCTAssertTrue(global.allCorrected)
        XCTAssertEqual(global.redirected.first?.reason, .redirected(fromUID: "hdmi", fromName: "Display"))
    }

    func testUnknownDeviceUIDFallsBackToUID() {
        let r = AudioCoverage.classify(snap([P(pid: 51, outputDeviceUIDs: ["gone"])]), context: ctx(scope: .correctedDeviceOnly))
        XCTAssertEqual(r.uncorrected.first?.reason, .otherDevice(deviceUID: "gone", deviceName: "gone"))
    }

    func testAggregateDefaultOutput() {
        for transport in [AudioTransportType.aggregate, .autoAggregate] {
            var m = multi; m.transport = transport
            let r = AudioCoverage.classify(snap([
                P(pid: 60, bundleID: "com.example.player"),                         // default → the aggregate
                P(pid: 61, bundleID: "com.example.explicit", outputDeviceUIDs: ["multi"]),
                P(pid: 62, bundleID: "com.example.other", outputDeviceUIDs: ["spk"]),
            ], devices: [speakers, m], defaultUID: "multi"), context: ctx(nil))
            XCTAssertEqual(r.deviceProblems, [.unsupportedDefaultOutput(uid: "multi", name: "Multi-Output Device")])
            XCTAssertEqual(Set(r.uncorrected.map(\.pid)), [60, 61])
            XCTAssertTrue(r.uncorrected.allSatisfy { $0.reason == .unsupportedOutput(deviceUID: "multi", deviceName: "Multi-Output Device") })
            // pid 62 plays to Speakers while the (failed) engine follows the aggregate default: moved/uncertain, not "missed".
            XCTAssertEqual(r.redirected.map(\.pid), [62])
        }
        // Nothing playing: the output problem alone.
        let idle = AudioCoverage.classify(snap([], devices: [multi], defaultUID: "multi"), context: ctx(nil))
        XCTAssertFalse(idle.allCorrected)
        XCTAssertTrue(idle.findings.isEmpty)
    }

    func testExclusionListByPIDAndBundleID() {
        let r = AudioCoverage.classify(snap([
            P(pid: 70, bundleID: "com.example.a"),
            P(pid: 71, bundleID: "com.example.b"),
            P(pid: 72, bundleID: "com.example.c"),
        ]), context: ctx(excludedPIDs: [70], excludedBundles: ["com.example.b"]))
        XCTAssertEqual(r.uncorrected.map(\.pid).sorted(), [70, 71])
        XCTAssertTrue(r.uncorrected.allSatisfy { $0.reason == .excluded })
    }

    func testIdleProcessesAreIgnored() {
        let r = AudioCoverage.classify(snap([P(pid: 80, isRunningOutput: false, outputDeviceUIDs: ["hdmi"])]),
                                       context: ctx(scope: .correctedDeviceOnly))
        XCTAssertTrue(r.findings.isEmpty)
        XCTAssertEqual(r.playingProcessCount, 0)
    }

    func testFollowDefaultWhenNoCorrectedDevice() {
        let r = AudioCoverage.classify(snap([P(pid: 90, outputDeviceUIDs: ["hdmi"])], defaultUID: "spk"),
                                       context: ctx(nil, scope: .correctedDeviceOnly))
        XCTAssertEqual(r.uncorrected.first?.reason, .otherDevice(deviceUID: "hdmi", deviceName: "Display"))
    }

    func testDuplicatePIDsAndOrdering() {
        var hogHDMI = hdmi; hogHDMI.hogModeOwnerPID = 101
        let r = AudioCoverage.classify(snap([
            P(pid: 100, bundleID: "z", name: "Zed", outputDeviceUIDs: ["hdmi"]),
            P(pid: 101, bundleID: "b", name: "Bravo", outputDeviceUIDs: ["hdmi"]),
            P(pid: 102, bundleID: "a", name: "Alpha", outputDeviceUIDs: ["hdmi"]),
            P(pid: 102, bundleID: "a", name: "Alpha", outputDeviceUIDs: ["hdmi"]),
        ], devices: [speakers, hogHDMI]), context: ctx(excludedPIDs: [102]))
        XCTAssertEqual(r.findings.map(\.pid), [102, 101, 100], "uncorrected first (by name), then redirected")
        XCTAssertEqual(r.playingProcessCount, 3)
    }

    // MARK: Live, read-only

    /// Enumerates the HAL process objects and output devices. Starts no I/O, creates no tap, plays nothing.
    func testLiveSnapshotEnumeratesWithoutError() {
        let s = AudioCoverage.snapshot(nameLookup: { pid, bundle in bundle.isEmpty ? nil : "\(bundle) (\(pid))" })
        XCTAssertEqual(Set(s.processes.map(\.pid)).count, s.processes.count, "one entry per process")
        XCTAssertTrue(s.processes.allSatisfy { $0.pid > 0 })
        if let d = s.defaultOutputUID { XCTAssertNotNil(s.device(uid: d), "default output is in the device list") }
        // Our own test process has touched the HAL, so it should be an audio client; it must never be reported.
        let r = AudioCoverage.classify(s, context: .product(correctedDeviceUID: nil))
        XCTAssertFalse(r.findings.contains { $0.pid == ProcessInfo.processInfo.processIdentifier })
        print("coverage live: \(s.processes.count) clients, \(s.processes.filter(\.isRunningOutput).count) playing, "
              + "\(s.devices.count) outputs, findings: \(r.findings.map { "\($0.pid) \($0.bundleID) \($0.reason)" })")
    }

    func testMonitorInstallsAndRemovesListeners() async throws {
        let m = AudioCoverageMonitor()
        XCTAssertFalse(m.isRunning)
        m.start {}
        XCTAssertTrue(m.isRunning)
        XCTAssertGreaterThanOrEqual(m.installedListenerCount, 3, "3 system listeners + per-process/device ones")
        m.stop()
        XCTAssertFalse(m.isRunning)
        XCTAssertEqual(m.installedListenerCount, 0)

        // Stream form: cancelling the consumer removes the listeners; the stream keeps the monitor alive meanwhile.
        let streamed = AudioCoverageMonitor()
        let task = Task { for await _ in streamed.changes() {} }
        for _ in 0..<100 where !streamed.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(streamed.isRunning)
        task.cancel()
        for _ in 0..<100 where streamed.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(streamed.isRunning)
        XCTAssertEqual(streamed.installedListenerCount, 0)
    }
}

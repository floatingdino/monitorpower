import AppKit
import Foundation
import MPAudio
import XCTest
@testable import MPAppKit

/// Coverage probe fake: a settable snapshot, a change stream the test drives, and counters.
final class FakeCoverageProbe: CoverageProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var _snapshot: AudioCoverage.Snapshot
    private var conts: [UUID: AsyncStream<Void>.Continuation] = [:]
    private(set) var snapshotCount = 0

    init(_ s: AudioCoverage.Snapshot = .init()) { _snapshot = s }

    func set(_ s: AudioCoverage.Snapshot, notify: Bool = true) {
        let cs: [AsyncStream<Void>.Continuation] = lock.withLock { _snapshot = s; return Array(conts.values) }
        if notify { cs.forEach { $0.yield(()) } }
    }
    var subscriberCount: Int { lock.withLock { conts.count } }
    var snapshots: Int { lock.withLock { snapshotCount } }

    func snapshot() -> AudioCoverage.Snapshot { lock.withLock { snapshotCount += 1; return _snapshot } }
    func changes() -> AsyncStream<Void> {
        AsyncStream { cont in
            let id = UUID()
            lock.withLock { conts[id] = cont }
            cont.onTermination = { [weak self] _ in self?.lock.withLock { _ = self?.conts.removeValue(forKey: id) } }
        }
    }
    @MainActor func appIcon(pid: Int32, bundleID: String) -> NSImage? { nil }
}

@MainActor
final class T42CoverageTests: XCTestCase {
    let spk = AudioCoverage.Device(uid: "spk", name: "Speakers")
    let hdmi = AudioCoverage.Device(uid: "hdmi", name: "Display", transport: .hdmi)

    var state = CoverageEngineState(correctionOn: true, correctedDeviceUID: "spk", correctedDeviceName: "Speakers")

    func makeModel(_ probe: FakeCoverageProbe) -> CoverageModel {
        CoverageModel(probe: probe, ignoredPIDs: [1]) { [unowned self] in self.state }
    }

    func clean() -> AudioCoverage.Snapshot {
        .init(processes: [.init(pid: 10, bundleID: "com.example.player", name: "Player")], devices: [spk, hdmi], defaultOutputUID: "spk")
    }

    func twoHogs() -> AudioCoverage.Snapshot {
        var s = spk; s.hogModeOwnerPID = 20
        var h = hdmi; h.hogModeOwnerPID = 21
        return .init(processes: [
            .init(pid: 20, bundleID: "com.example.daw", name: "DAW", isRunningOutput: false),
            .init(pid: 21, bundleID: "com.example.hires", name: "HiRes", outputDeviceUIDs: ["hdmi"]),
            .init(pid: 22, bundleID: "com.example.chat", name: "Chat", outputDeviceUIDs: ["hdmi"]),
            .init(pid: 1, bundleID: "com.monitorpower.app", outputDeviceUIDs: ["hdmi"]),
        ], devices: [s, h], defaultOutputUID: "spk")
    }

    func testAllCorrectedHeadline() async {
        let probe = FakeCoverageProbe(clean())
        let m = makeModel(probe)
        XCTAssertEqual(m.headline, "Checking what's corrected…")
        await m.refresh()
        XCTAssertTrue(m.isApplicable)
        XCTAssertTrue(m.allCorrected)
        XCTAssertEqual(m.headline, "All audio corrected")
        XCTAssertTrue(m.items.isEmpty)
        XCTAssertTrue(m.notes.isEmpty)
    }

    func testUncorrectedAppsWithReasonsAndFixes() async {
        state.tapKind = .global   // T50: apps on other devices are "moved" only on the global fallback tap
        let m = makeModel(FakeCoverageProbe(twoHogs()))
        await m.refresh()
        XCTAssertEqual(m.headline, "2 apps not corrected")
        XCTAssertEqual(m.items.map(\.appName), ["DAW", "HiRes"], "the corrected-device hog is not listed twice")
        XCTAssertTrue(m.items.allSatisfy { $0.kind == .hogMode && $0.isUncorrected })
        XCTAssertTrue(m.items[0].reason.contains("Speakers"))
        XCTAssertTrue(m.items[0].fix.contains("DAW"))
        XCTAssertEqual(m.notes.map(\.appName), ["Chat"])
        XCTAssertEqual(m.notes.first?.kind, .redirected)
        XCTAssertTrue(m.notes.first?.reason.contains("not yet verified") == true)
        XCTAssertFalse(m.items.contains { $0.pid == 1 } || m.notes.contains { $0.pid == 1 }, "our own process is never listed")
    }

    func testSingularHeadlineAndNameFallbacks() async {
        let probe = FakeCoverageProbe(.init(processes: [.init(pid: 30, bundleID: "", outputDeviceUIDs: ["hdmi"]),
                                                        .init(pid: 31, bundleID: "com.example.x", outputDeviceUIDs: ["hdmi"])],
                                            devices: [spk, hdmi], defaultOutputUID: "spk"))
        let m = CoverageModel(probe: probe, excludedPIDs: [30, 31], ignoredPIDs: []) { [unowned self] in self.state }
        await m.refresh()
        XCTAssertEqual(m.headline, "2 apps not corrected")
        XCTAssertEqual(Set(m.items.map(\.appName)), ["Process 30", "com.example.x"])
        XCTAssertEqual(Set(m.items.map(\.kind)), [.excluded])
        probe.set(.init(processes: [.init(pid: 31, bundleID: "com.example.x", outputDeviceUIDs: ["hdmi"])],
                        devices: [spk, hdmi], defaultOutputUID: "spk"), notify: false)
        await m.refresh()
        XCTAssertEqual(m.headline, "1 app not corrected")
        XCTAssertTrue(m.items[0].fix.contains("com.example.x"))
    }

    func testAggregateDefaultOutputShowsOutputRow() async {
        let multi = AudioCoverage.Device(uid: "multi", name: "Multi-Output Device", transport: .aggregate)
        state = CoverageEngineState(correctionOn: true)
        let m = makeModel(FakeCoverageProbe(.init(processes: [], devices: [multi], defaultOutputUID: "multi")))
        await m.refresh()
        XCTAssertEqual(m.headline, "Output can't be corrected")
        XCTAssertEqual(m.items.map(\.kind), [.device])
        XCTAssertNil(m.items[0].pid)
    }

    func testObservesOnlyWhileVisibleAndOn() async {
        let probe = FakeCoverageProbe(clean())
        let m = makeModel(probe)
        XCTAssertEqual(probe.snapshots, 0, "nothing is read until the menu is shown")
        m.setVisible(true)
        await waitUntil { m.report != nil && probe.subscriberCount == 1 }
        XCTAssertEqual(m.headline, "All audio corrected")

        probe.set(twoHogs())
        await waitUntil { m.headline == "2 apps not corrected" }

        m.setVisible(false)
        await waitUntil { probe.subscriberCount == 0 }
        let reads = probe.snapshots
        probe.set(clean())
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(probe.snapshots, reads, "no reads while hidden")
    }

    func testCorrectionOffHidesLineAndStopsObserving() async {
        let probe = FakeCoverageProbe(twoHogs())
        let m = makeModel(probe)
        m.setVisible(true)
        await waitUntil { m.report != nil }
        state.correctionOn = false
        m.engineStateChanged()
        XCTAssertFalse(m.isApplicable)
        XCTAssertNil(m.report)
        XCTAssertTrue(m.items.isEmpty)
        await waitUntil { probe.subscriberCount == 0 }
        await m.refresh()
        XCTAssertNil(m.report, "refresh does nothing while correction is off")

        state.correctionOn = true
        m.engineStateChanged()
        await waitUntil { m.headline == "2 apps not corrected" && probe.subscriberCount == 1 }
        m.stop()
    }

    func testAppModelStateAndEnvironmentProbe() async throws {
        let h = try Harness()
        defer { h.cleanup() }
        var env = h.environment
        let probe = FakeCoverageProbe(clean())
        env.coverage = probe
        let app = AppModel(environment: env)
        await app.launch()
        XCTAssertFalse(app.coverageEngineState.correctionOn)
        let m = app.makeCoverageModel()
        XCTAssertTrue(m.probe === probe, "the environment's probe is used")
        XCTAssertFalse(m.isApplicable)
        await app.acknowledgeIntroAndStart()
        let s = app.coverageEngineState
        XCTAssertTrue(s.correctionOn)
        XCTAssertEqual(s.correctedDeviceUID, Devices.speakers.uid)
        m.engineStateChanged()
        XCTAssertTrue(m.isApplicable)
        app.shutdown()
    }

    func testPreviewScenesReachBothStates() {
        let ok = PreviewCoverage.model(PreviewCoverage.allCorrected)
        let bad = PreviewCoverage.model(PreviewCoverage.twoUncorrected)
        XCTAssertEqual(ok.headline, "All audio corrected")
        XCTAssertEqual(bad.headline, "2 apps not corrected")
        XCTAssertEqual(bad.notes.count, 1)
    }
}

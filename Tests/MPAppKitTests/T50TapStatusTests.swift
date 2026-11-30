import AppKit
import Foundation
import MPAudio
import MPEngine
import XCTest
@testable import MPAppKit

/// T50: the coverage indicator follows the running tap, and the menu warns while the engine runs its
/// compatibility (global mixdown) tap.
@MainActor
final class T50TapStatusTests: XCTestCase {
    let spk = AudioCoverage.Device(uid: "spk", name: "Speakers")
    let hdmi = AudioCoverage.Device(uid: "hdmi", name: "Display", transport: .hdmi)

    var state = CoverageEngineState(correctionOn: true, correctedDeviceUID: "spk", correctedDeviceName: "Speakers",
                                    tapKind: .outputDeviceStream)

    func makeModel(_ probe: FakeCoverageProbe) -> CoverageModel {
        CoverageModel(probe: probe, ignoredPIDs: [1]) { [unowned self] in self.state }
    }

    /// A player on the corrected output and a video app pinned to the display.
    func onOtherDevice() -> AudioCoverage.Snapshot {
        .init(processes: [.init(pid: 10, bundleID: "com.example.player", name: "Player", outputDeviceUIDs: ["spk"]),
                          .init(pid: 11, bundleID: "com.example.video", name: "Video", outputDeviceUIDs: ["hdmi"])],
              devices: [spk, hdmi], defaultOutputUID: "spk")
    }

    // MARK: Scope selection

    func testScopePerTapKind() {
        let expected: [CorrectionEngine.TapKind?: AudioCoverage.TapScope] = [
            .outputDeviceStream: .correctedDeviceOnly, .outputDeviceOnly: .correctedDeviceOnly,
            .processesStream: .correctedDeviceOnly, .global: .allProcesses, .processesMixdown: .allProcesses,
            nil: .correctedDeviceOnly,
        ]
        for (kind, scope) in expected {
            XCTAssertEqual(CoverageEngineState.tapScope(for: kind), scope, "\(String(describing: kind))")
            XCTAssertEqual(CoverageEngineState(correctionOn: true, tapKind: kind).tapScope, scope)
        }
    }

    // MARK: An app on another device

    func testDeviceStreamTapListsOtherDeviceAsInformational() async {
        let m = makeModel(FakeCoverageProbe(onOtherDevice()))
        await m.refresh()
        XCTAssertEqual(m.tapScope, .correctedDeviceOnly)
        XCTAssertEqual(m.headline, "All audio on Speakers corrected", "an app on another output doesn't count")
        XCTAssertEqual(m.uncorrectedAppCount, 0)
        XCTAssertTrue(m.items.isEmpty)
        XCTAssertTrue(m.allCorrected)
        XCTAssertEqual(m.notes.map(\.appName), ["Video"])
        let row = m.notes[0]
        XCTAssertEqual(row.kind, .otherDevice)
        XCTAssertTrue(row.isUncorrected)
        XCTAssertFalse(row.isProblem)
        XCTAssertEqual(row.reason, "Not corrected: playing to Display.")
        XCTAssertTrue(row.fix.contains("Switch Video's output to Speakers"), row.fix)
        XCTAssertTrue(row.fix.contains("Display"), row.fix)
        XCTAssertEqual(m.notesTitle, "Playing to other outputs (not corrected)")
    }

    func testGlobalFallbackTapNotesOtherDeviceAsMoved() async {
        state.tapKind = .global
        let m = makeModel(FakeCoverageProbe(onOtherDevice()))
        await m.refresh()
        XCTAssertEqual(m.tapScope, .allProcesses)
        XCTAssertEqual(m.headline, "All audio corrected")
        XCTAssertTrue(m.items.isEmpty)
        XCTAssertEqual(m.notes.map(\.kind), [.redirected])
        XCTAssertFalse(m.notes[0].isProblem)
        XCTAssertTrue(m.notes[0].reason.contains("Speakers"))
        XCTAssertEqual(m.notesTitle, "Moved to the corrected output")
    }

    func testOtherDeviceAppDoesNotCountNextToARealProblem() async {
        var hogged = hdmi; hogged.hogModeOwnerPID = 12
        let s = AudioCoverage.Snapshot(processes: [
            .init(pid: 11, bundleID: "com.example.video", name: "Video", outputDeviceUIDs: ["hdmi"]),
            .init(pid: 12, bundleID: "com.example.hires", name: "HiRes", outputDeviceUIDs: ["hdmi"]),
        ], devices: [spk, hogged], defaultOutputUID: "spk")
        let m = makeModel(FakeCoverageProbe(s))
        await m.refresh()
        XCTAssertEqual(m.headline, "1 app not corrected")
        XCTAssertEqual(m.items.map(\.appName), ["HiRes"])
        XCTAssertEqual(m.notes.map(\.appName), ["Video"])
    }

    func testScopeFollowsEngineStatusChangeWithoutNewSnapshot() async {
        let probe = FakeCoverageProbe(onOtherDevice())
        let m = makeModel(probe)
        m.setVisible(true)
        await waitUntil { m.report != nil }
        XCTAssertEqual(m.notes.first?.kind, .otherDevice)
        let reads = probe.snapshots
        state.tapKind = .global            // the engine fell back
        m.engineStateChanged()
        XCTAssertEqual(m.notes.first?.kind, .redirected, "reclassified at once")
        XCTAssertEqual(probe.snapshots, reads, "from the last snapshot, no new HAL read")
        state.tapKind = .outputDeviceStream
        m.engineStateChanged()
        XCTAssertEqual(m.notes.first?.kind, .otherDevice)
        m.stop()
    }

    // MARK: Compatibility-tap warning

    func status(kind: CorrectionEngine.TapKind?, gainUnknown: Bool, reason: String? = nil,
                phase: EnginePhase = .running) -> EngineStatus {
        var s = EngineStatus(phase: phase)
        s.tapKind = kind; s.tapGainUnknown = gainUnknown; s.tapFallbackReason = reason
        return s
    }

    func testWarningVisibility() {
        XCTAssertNil(TapFallbackWarning(correctionOn: true, status: status(kind: .outputDeviceStream, gainUnknown: false)),
                     "normal device-stream tap: no warning")
        XCTAssertNil(TapFallbackWarning(correctionOn: false, status: status(kind: .global, gainUnknown: true, reason: "x")),
                     "correction off: no warning")
        XCTAssertNil(TapFallbackWarning(correctionOn: true, status: status(kind: nil, gainUnknown: false, phase: .stopped)))
        let w = TapFallbackWarning(correctionOn: true, status: status(kind: .global, gainUnknown: true,
                                                                      reason: "main outputs 1–2 are not all on one output stream"))
        XCTAssertNotNil(w)
        XCTAssertEqual(w?.capturesOtherOutputs, true)
        XCTAssertEqual(w?.technicalReason, "main outputs 1–2 are not all on one output stream")
        XCTAssertTrue(w?.explanation.contains("compatibility tap") == true)
        XCTAssertTrue(w?.explanation.contains("other outputs") == true)
        // Experimental device-only mixdown: unknown gain, but other outputs are left alone.
        let d = TapFallbackWarning(correctionOn: true, status: status(kind: .outputDeviceOnly, gainUnknown: true))
        XCTAssertEqual(d?.capturesOtherOutputs, false)
        XCTAssertNil(d?.technicalReason)
        XCTAssertFalse(d?.explanation.contains("other outputs") == true)
        XCTAssertEqual(TapFallbackWarning.headline, "Level may be reduced (compatibility tap)")
    }

    func testPlainReasons() {
        let cases: [(String?, String)] = [
            (nil, "isn't available"),
            ("", "isn't available"),
            ("main outputs 3–4 are not all on one output stream", "separate streams"),
            ("the device's output streams could not be read", "didn't report"),
            ("output stream 0 has 64 channels (at most 32 supported)", "more channels"),
            ("device-stream tap failed: coreAudio(\"x\")", "wouldn't start"),
            ("something new", "couldn't be used"),
        ]
        for (raw, needle) in cases {
            XCTAssertTrue(TapFallbackWarning.plainReason(raw).contains(needle), "\(String(describing: raw)) → \(TapFallbackWarning.plainReason(raw))")
        }
    }

    func testAppModelWarningAndCoverageStateFollowEngine() async throws {
        let h = try Harness()
        defer { h.cleanup() }
        let app = AppModel(environment: h.environment)
        await app.launch()
        XCTAssertNil(app.tapFallbackWarning, "correction off")
        await app.acknowledgeIntroAndStart()
        XCTAssertTrue(app.coverageEngineState.correctionOn)
        XCTAssertNil(app.tapFallbackWarning, "the fake engine reports no unknown-gain tap")
        XCTAssertEqual(app.coverageEngineState.tapKind, app.engineStatus.tapKind)
        app.shutdown()
    }

    // MARK: Previews

    func testPreviewScenesRender() throws {
        let other = PreviewCoverage.model(PreviewCoverage.otherDevice)
        XCTAssertEqual(other.headline, "All audio on \(PreviewCoverage.interface.name) corrected")
        XCTAssertEqual(PreviewCoverage.model(PreviewCoverage.otherDevice, tapKind: .global).headline, "All audio corrected")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MPT50Previews-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var written: [String] = [], failures: [String] = []
        let problems = CoveragePreviews.render { name, view, size, dark in
            do { _ = try PreviewRenderer.render(view, size: size, dark: dark, to: dir.appendingPathComponent(name + ".png")); written.append(name) }
            catch { failures.append("\(name): \(error)") }
        }
        XCTAssertEqual(problems, [])
        XCTAssertEqual(failures, [])
        XCTAssertEqual(written, CoveragePreviews.names)
        for n in ["tap-fallback-warning", "coverage-list-other-device"] {
            let size = (try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(n + ".png").path)[.size] as? Int) ?? 0
            XCTAssertGreaterThan(size, 5_000, n)
        }
    }
}

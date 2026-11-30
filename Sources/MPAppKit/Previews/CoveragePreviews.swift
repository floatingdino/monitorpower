import CoreGraphics
import Foundation
import MPAudio
import SwiftUI

/// Invented coverage snapshots (T42). PIDs are far above anything macOS hands out, so no real app's icon or name is
/// ever picked up while rendering.
enum PreviewCoverage {
    static let interface = AudioCoverage.Device(uid: PreviewDevices.interface.uid, name: PreviewDevices.interface.name)
    static let laptop = AudioCoverage.Device(uid: PreviewDevices.laptop.uid, name: PreviewDevices.laptop.name, transport: .builtIn)
    static let dac = AudioCoverage.Device(uid: "preview.dac", name: "Desktop USB DAC")

    /// Two apps playing through the default output: everything is corrected.
    static let allCorrected = AudioCoverage.Snapshot(
        processes: [
            .init(pid: 9_000_001, bundleID: "com.example.player", name: "Example Player", outputDeviceUIDs: [interface.uid]),
            .init(pid: 9_000_002, bundleID: "com.example.browser", name: "Example Browser"),
        ],
        devices: [interface, laptop], defaultOutputUID: interface.uid)

    /// A DAW and a hi-res player each holding a device in hog mode, plus a chat app pinned to the laptop speakers.
    static let twoUncorrected: AudioCoverage.Snapshot = {
        var hogLaptop = laptop; hogLaptop.hogModeOwnerPID = 9_000_010
        var hogDAC = dac; hogDAC.hogModeOwnerPID = 9_000_011
        return AudioCoverage.Snapshot(
            processes: [
                .init(pid: 9_000_002, bundleID: "com.example.browser", name: "Example Browser"),
                .init(pid: 9_000_010, bundleID: "com.example.daw", name: "Example DAW", outputDeviceUIDs: [laptop.uid]),
                .init(pid: 9_000_011, bundleID: "com.example.hires", name: "Example Hi-Res Player", outputDeviceUIDs: [dac.uid]),
                .init(pid: 9_000_012, bundleID: "com.example.chat", name: "Example Chat", outputDeviceUIDs: [laptop.uid]),
            ],
            devices: [interface, hogLaptop, hogDAC], defaultOutputUID: interface.uid)
    }()

    static let state = CoverageEngineState(correctionOn: true, correctedDeviceUID: interface.uid, correctedDeviceName: interface.name)

    @MainActor
    static func model(_ snapshot: AudioCoverage.Snapshot) -> CoverageModel {
        let m = CoverageModel(probe: StaticCoverageProbe(snapshot), state: { state })
        m.apply(snapshot)
        return m
    }
}

/// Offscreen renders of the coverage line and list (T42), called from `PreviewRenderer.renderAll`.
@MainActor
enum CoveragePreviews {
    static let names = ["coverage-line-ok", "coverage-line-uncorrected", "coverage-list-ok",
                        "coverage-list-uncorrected", "coverage-list-uncorrected-dark"]

    /// Returns problems (empty when both states came out as expected).
    static func render(save: (String, AnyView, CGSize, Bool) -> Void) -> [String] {
        var problems: [String] = []
        let ok = PreviewCoverage.model(PreviewCoverage.allCorrected)
        let bad = PreviewCoverage.model(PreviewCoverage.twoUncorrected)
        // The line as it sits in the menu, with the popover's content under it (popovers don't render offscreen).
        func lineScene(_ m: CoverageModel) -> AnyView {
            AnyView(VStack(alignment: .leading, spacing: 8) {
                CoverageMenuLine(model: m)
                Divider()
                CoverageListView(model: m)
            }.padding(12).frame(width: 360, alignment: .topLeading))
        }
        save("coverage-line-ok", lineScene(ok), CGSize(width: 360, height: 240), false)
        save("coverage-line-uncorrected", lineScene(bad), CGSize(width: 360, height: 480), false)
        save("coverage-list-ok", AnyView(CoverageListView(model: ok).frame(width: 360)), CGSize(width: 360, height: 180), false)
        save("coverage-list-uncorrected", AnyView(CoverageListView(model: bad).frame(width: 360)), CGSize(width: 360, height: 420), false)
        save("coverage-list-uncorrected-dark", AnyView(CoverageListView(model: bad).frame(width: 360)), CGSize(width: 360, height: 420), true)
        if ok.headline != "All audio corrected" { problems.append("coverage: all-corrected state shows \"\(ok.headline)\"") }
        if bad.headline != "2 apps not corrected" { problems.append("coverage: uncorrected state shows \"\(bad.headline)\"") }
        return problems
    }
}

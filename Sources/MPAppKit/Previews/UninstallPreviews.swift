import CoreGraphics
import Foundation
import MPAudio
import SwiftUI

/// Offscreen renders of the uninstall section and sheet (T62) with an invented Mac: driver installed and the
/// default input on "MonitorPower Mic". Nothing real is read or touched.
@MainActor
enum UninstallPreviews {
    static let names = ["uninstall-section", "uninstall-sheet", "uninstall-sheet-dark", "uninstall-results", "uninstall-cancelled"]

    static func render(save: (String, AnyView, CGSize, Bool) -> Void) async -> [String] {
        var problems: [String] = []
        let sheetSize = CGSize(width: 600, height: 640)

        let section = UninstallModel(system: PreviewUninstallSystem(), dryRun: false)
        save(names[0], AnyView(Form { UninstallSection(model: section) }.formStyle(.grouped).frame(width: 640)), CGSize(width: 660, height: 160), false)

        let m = UninstallModel(system: PreviewUninstallSystem(), dryRun: false)
        m.refresh()
        if m.options != UninstallOptions(removeDriver: true, removeSettings: true, trashUserData: false) {
            problems.append("uninstall preview: unexpected default options \(m.options)")
        }
        save(names[1], AnyView(UninstallSheet(model: m, close: {})), sheetSize, false)
        save(names[2], AnyView(UninstallSheet(model: m, close: {})), sheetSize, true)

        await m.run()
        if m.results.contains(where: { $0.status.isProblem }) { problems.append("uninstall preview: a step failed: \(m.results)") }
        save(names[3], AnyView(UninstallSheet(model: m, close: {})), CGSize(width: 600, height: 1000), false)

        let c = UninstallModel(system: PreviewUninstallSystem(removal: .cancelled), dryRun: false)
        c.refresh()
        await c.run()
        save(names[4], AnyView(UninstallSheet(model: c, close: {})), CGSize(width: 600, height: 1000), false)
        return problems
    }
}

/// An invented Mac for previews: every side effect only updates in-memory state.
@MainActor
final class PreviewUninstallSystem: UninstallSystem {
    let locations: UninstallLocations
    let bundleID = UninstallConstants.appBundleID
    var removal: DriverRemovalOutcome
    private var present: [String: Int64]
    private var defaults = UninstallDefaults(inputUID: MonitorPowerVirtualDevice.micUID, outputUID: "builtin-out", systemOutputUID: "builtin-out")
    private var driverPresent = true

    init(removal: DriverRemovalOutcome = .removed(trashedAt: "/Users/you/.Trash/MonitorPowerDevice.driver.20261204-101500", coreAudioRestarted: true)) {
        self.removal = removal
        let home = URL(fileURLWithPath: "/Users/you/Library", isDirectory: true)
        let support = home.appendingPathComponent("Application Support/MonitorPower", isDirectory: true)
        let paths = AppPaths(support: support, autoEqCache: home.appendingPathComponent("Caches/MonitorPower/AutoEq", isDirectory: true))
        locations = .from(paths: paths, userCaches: home.appendingPathComponent("Caches/MonitorPower", isDirectory: true),
                          preferencesDirectory: home.appendingPathComponent("Preferences", isDirectory: true), bundleID: bundleID)
        present = [
            support.appendingPathComponent("app-settings.json").path: 6_000,
            support.appendingPathComponent("input-strips.json").path: 2_000,
            home.appendingPathComponent("Caches/MonitorPower").path: 3_400_000,
            home.appendingPathComponent("Preferences/\(UninstallConstants.appBundleID).plist").path: 4_000,
            support.appendingPathComponent("Profiles").path: 820_000,
            support.appendingPathComponent("assignments.json").path: 1_500,
            support.appendingPathComponent("MicCalibrations").path: 12_000,
            support.appendingPathComponent("History").path: 2_600_000,
            support.path: 3_441_500,
        ]
    }

    func driverOnDisk() -> Bool { driverPresent }
    func driverLoaded() -> Bool { driverPresent }
    func driverBytes() -> Int64? { driverPresent ? 1_050_000 : nil }
    func size(of url: URL) -> Int64? { present[url.path] }
    func devices() -> [UninstallDevice] {
        [UninstallDevice(uid: "builtin-mic", name: "MacBook Pro Microphone", hasInput: true, transport: "builtIn"),
         UninstallDevice(uid: "builtin-out", name: "MacBook Pro Speakers", hasOutput: true, transport: "builtIn"),
         UninstallDevice(uid: "usb-2i4", name: "Scarlett 2i4 USB", hasInput: true, hasOutput: true, transport: "usb"),
         UninstallDevice(uid: MonitorPowerVirtualDevice.micUID, name: "MonitorPower Mic", hasInput: true, transport: "virtual")]
    }
    func currentDefaults() -> UninstallDefaults { defaults }
    func rememberedDefaultInputUID() -> String? { "usb-2i4" }
    func loginItemEnabled() -> Bool { false }
    func stopAudio() async {}
    func setDefaultInput(uid: String) throws { defaults.inputUID = uid }
    func setDefaultOutput(uid: String) throws { defaults.outputUID = uid; defaults.systemOutputUID = uid }
    func removeDriver() async -> DriverRemovalOutcome {
        if case .removed = removal { driverPresent = false }
        return removal
    }
    func trash(_ url: URL) throws { present[url.path] = nil }
    func resetPreferences(domain: String) throws { present = present.filter { !$0.key.hasSuffix("\(domain).plist") } }
    func unregisterLoginItem() throws {}
}

import Foundation
import MPAudio
import XCTest
@testable import MPAppKit

/// Records every call; side effects only change in-memory state. Never touches the real Mac.
@MainActor
final class FakeUninstallSystem: UninstallSystem {
    let locations: UninstallLocations
    let bundleID = "com.monitorpower.app"
    var calls: [String] = []
    var existing: [String: Int64] = [:]
    var driverDisk = true
    var driverLoad = true
    var defaults = UninstallDefaults(inputUID: "builtin-mic", outputUID: "builtin-out", systemOutputUID: "builtin-out")
    var remembered: String?
    var loginItem = false
    var deviceList: [UninstallDevice] = [
        UninstallDevice(uid: "builtin-mic", name: "Built-in Mic", hasInput: true, transport: "builtIn"),
        UninstallDevice(uid: "builtin-out", name: "Built-in Speakers", hasOutput: true, transport: "builtIn"),
        UninstallDevice(uid: "usb", name: "Scarlett", hasInput: true, hasOutput: true, transport: "usb"),
        UninstallDevice(uid: MonitorPowerVirtualDevice.micUID, name: "MonitorPower Mic", hasInput: true, transport: "virtual"),
        UninstallDevice(uid: MonitorPowerVirtualDevice.outputUID, name: "MonitorPower Output", hasOutput: true, transport: "virtual"),
    ]
    var removal: DriverRemovalOutcome = .removed(trashedAt: "/Users/x/.Trash/MonitorPowerDevice.driver.1", coreAudioRestarted: true)
    var failTrash: Set<String> = []
    /// Called by `stopAudio` (e.g. the processed mic restoring the input itself).
    var onStop: (() -> Void)?

    init(root: URL = URL(fileURLWithPath: "/fake/Library", isDirectory: true)) {
        let support = root.appendingPathComponent("Application Support/MonitorPower", isDirectory: true)
        let paths = AppPaths(support: support, autoEqCache: root.appendingPathComponent("Caches/MonitorPower/AutoEq", isDirectory: true))
        locations = .from(paths: paths, userCaches: root.appendingPathComponent("Caches/MonitorPower", isDirectory: true),
                          preferencesDirectory: root.appendingPathComponent("Preferences", isDirectory: true), bundleID: bundleID)
        for u in locations.settings + locations.caches + locations.profiles + locations.measurements { existing[u.path] = 1000 }
        existing[locations.preferencesFile!.path] = 10
        existing[locations.support.path] = 5000
    }

    func driverOnDisk() -> Bool { driverDisk }
    func driverLoaded() -> Bool { driverLoad }
    func driverBytes() -> Int64? { driverDisk ? 1_000_000 : nil }
    func size(of url: URL) -> Int64? { existing[url.path] }
    func devices() -> [UninstallDevice] { deviceList }
    func currentDefaults() -> UninstallDefaults { defaults }
    func rememberedDefaultInputUID() -> String? { remembered }
    func loginItemEnabled() -> Bool { loginItem }

    func stopAudio() async { calls.append("stop"); onStop?() }
    func setDefaultInput(uid: String) throws { calls.append("input:\(uid)"); defaults.inputUID = uid }
    func setDefaultOutput(uid: String) throws { calls.append("output:\(uid)"); defaults.outputUID = uid; defaults.systemOutputUID = uid }
    func removeDriver() async -> DriverRemovalOutcome { calls.append("driver"); return removal }
    func trash(_ url: URL) throws {
        calls.append("trash:\(UninstallStep.shortName(url))")
        if failTrash.contains(url.lastPathComponent) { throw CocoaError(.fileWriteNoPermission) }
        existing[url.path] = nil
    }
    func resetPreferences(domain: String) throws { calls.append("prefs:\(domain)") }
    func unregisterLoginItem() throws { calls.append("loginItem") }
}

@MainActor
final class T62UninstallTests: XCTestCase {
    // MARK: Inventory and defaults

    func testInventoryListsWhatExistsAndDefaultsKeepUserData() {
        let s = FakeUninstallSystem()
        s.existing[s.locations.support.appendingPathComponent("Targets").path] = nil
        let m = UninstallModel(system: s, dryRun: false)
        m.refresh()
        let inv = try! XCTUnwrap(m.inventory)
        XCTAssertTrue(inv.driverInstalled)
        XCTAssertEqual(inv.settings.map { $0.url.lastPathComponent }, ["app-settings.json", "input-strips.json"])
        XCTAssertEqual(inv.caches.map { UninstallStep.shortName($0.url) }, ["Caches/MonitorPower"], "AutoEq cache is inside Caches/MonitorPower, listed once")
        XCTAssertEqual(inv.profiles.map { $0.url.lastPathComponent }, ["Profiles", "assignments.json", "MicCalibrations"])
        XCTAssertEqual(inv.measurements.map { $0.url.lastPathComponent }, ["History"])
        XCTAssertNotNil(inv.preferences)
        XCTAssertEqual(inv.userDataBytes, 4000)
        XCTAssertEqual(m.options, UninstallOptions(removeDriver: true, removeSettings: true, trashUserData: false))
        XCTAssertTrue(s.calls.isEmpty, "refresh only reads")
    }

    func testDriverOptionIsOffWhenNotInstalled() {
        let s = FakeUninstallSystem()
        s.driverDisk = false; s.driverLoad = false
        let m = UninstallModel(system: s, dryRun: false)
        m.refresh()
        XCTAssertFalse(m.options.removeDriver)
        XCTAssertFalse(m.plannedSteps.contains(.removeDriver))
    }

    func testLocationsWithSupportOverrideKeepAutoEqCacheInsideSupport() {
        let support = URL(fileURLWithPath: "/tmp/x/Support", isDirectory: true)
        let loc = UninstallLocations.from(paths: AppPaths(support: support), userCaches: nil, preferencesDirectory: nil, bundleID: nil)
        XCTAssertEqual(loc.caches, [support.appendingPathComponent("AutoEqCache", isDirectory: true)])
        XCTAssertNil(loc.preferencesFile)
        XCTAssertNil(loc.preferencesDomain)
    }

    // MARK: Default-device decisions

    func testInputDecisionPrefersRememberedThenBuiltIn() {
        let devs = FakeUninstallSystem().deviceList
        let mic = MonitorPowerVirtualDevice.micUID
        XCTAssertEqual(UninstallModel.inputDecision(current: "usb", remembered: nil, devices: devs), .notNeeded)
        XCTAssertEqual(UninstallModel.inputDecision(current: nil, remembered: nil, devices: devs), .notNeeded)
        guard case .switchTo(let d, true) = UninstallModel.inputDecision(current: mic, remembered: "usb", devices: devs) else { return XCTFail() }
        XCTAssertEqual(d.uid, "usb")
        // Remembered device unplugged → built-in.
        guard case .switchTo(let b, false) = UninstallModel.inputDecision(current: mic, remembered: "gone", devices: devs) else { return XCTFail() }
        XCTAssertEqual(b.uid, "builtin-mic")
        // Remembered UID pointing at our own device is never used.
        guard case .switchTo(let c, false) = UninstallModel.inputDecision(current: mic, remembered: mic, devices: devs) else { return XCTFail() }
        XCTAssertEqual(c.uid, "builtin-mic")
        // Only MonitorPower inputs left.
        XCTAssertEqual(UninstallModel.inputDecision(current: mic, remembered: nil, devices: devs.filter(\.isMonitorPower)), .noCandidate)
    }

    func testOutputDecisionPrefersPhysicalOverOtherVirtual() {
        let out = MonitorPowerVirtualDevice.outputUID
        let devs = [UninstallDevice(uid: "bh", name: "BlackHole", hasOutput: true, transport: "virtual"),
                    UninstallDevice(uid: "usb", name: "Scarlett", hasOutput: true, transport: "usb"),
                    UninstallDevice(uid: out, name: "MonitorPower Output", hasOutput: true, transport: "virtual")]
        guard case .switchTo(let d, false) = UninstallModel.outputDecision(current: out, devices: devs) else { return XCTFail() }
        XCTAssertEqual(d.uid, "usb")
        XCTAssertEqual(UninstallModel.outputDecision(current: "usb", devices: devs), .notNeeded)
    }

    // MARK: Plan and order

    func testStepOrderRestoresDefaultsBeforeRemovingDriver() {
        let s = FakeUninstallSystem()
        s.defaults = UninstallDefaults(inputUID: MonitorPowerVirtualDevice.micUID, outputUID: "builtin-out", systemOutputUID: MonitorPowerVirtualDevice.outputUID)
        s.remembered = "usb"
        s.loginItem = true
        let m = UninstallModel(system: s, dryRun: false)
        m.refresh()
        m.options.trashUserData = true
        let steps = m.plannedSteps
        let usb = s.deviceList[2], speakers = s.deviceList[1]
        XCTAssertEqual(Array(steps.prefix(4)), [.stopAudio, .restoreDefaultInput(usb), .restoreDefaultOutput(speakers), .removeDriver])
        XCTAssertEqual(steps[4], .unregisterLoginItem)
        XCTAssertEqual(steps.last, .trashSupportFolder(s.locations.support))
        let trashGroups = steps.compactMap { if case .trash(_, let g) = $0 { g } else { nil } }
        XCTAssertEqual(trashGroups, [.settings, .settings, .caches, .profiles, .profiles, .profiles, .profiles, .measurements])
        XCTAssertTrue(steps.contains(.resetPreferences(domain: "com.monitorpower.app")))
    }

    func testNoDefaultSwitchWhenDriverIsKept() {
        let s = FakeUninstallSystem()
        s.defaults.inputUID = MonitorPowerVirtualDevice.micUID
        let m = UninstallModel(system: s, dryRun: false)
        m.refresh()
        m.options.removeDriver = false
        XCTAssertFalse(m.plannedSteps.contains { if case .restoreDefaultInput = $0 { true } else { false } })
        XCTAssertFalse(m.plannedSteps.contains(.removeDriver))
    }

    func testNothingSelectedMeansNoPlanAndNoRun() async {
        let s = FakeUninstallSystem()
        let m = UninstallModel(system: s, dryRun: false)
        m.refresh()
        m.options = UninstallOptions(removeDriver: false, removeSettings: false, trashUserData: false)
        XCTAssertTrue(m.plannedSteps.isEmpty)
        XCTAssertFalse(m.canRun)
        await m.run()
        XCTAssertTrue(s.calls.isEmpty)
    }

    func testRunWithoutRefreshDoesNothing() async {
        let s = FakeUninstallSystem()
        let m = UninstallModel(system: s, dryRun: false)
        await m.run()
        XCTAssertTrue(s.calls.isEmpty, "nothing runs without the sheet's inventory and confirmation")
    }

    // MARK: Run

    func testFullRunCallsSideEffectsInOrderAndNeverTrashesUserDataByDefault() async {
        let s = FakeUninstallSystem()
        s.defaults.inputUID = MonitorPowerVirtualDevice.micUID
        s.remembered = "usb"
        let m = UninstallModel(system: s, dryRun: false)
        m.refresh()
        await m.run()
        XCTAssertEqual(s.calls, ["stop", "input:usb", "driver",
                                 "trash:MonitorPower/app-settings.json", "trash:MonitorPower/input-strips.json",
                                 "trash:Caches/MonitorPower", "prefs:com.monitorpower.app"])
        XCTAssertFalse(s.calls.contains { $0.contains("Profiles") || $0.contains("History") })
        XCTAssertTrue(m.finished)
        XCTAssertFalse(m.halted)
        XCTAssertFalse(m.results.contains { $0.status.isProblem })
        XCTAssertEqual(m.summary, "Done. Finish with the steps below.")
        XCTAssertFalse(m.canRun, "one run per confirmation")
    }

    func testInputAlreadyRestoredByStoppingTheProcessedMicIsNotSwitchedAgain() async {
        let s = FakeUninstallSystem()
        s.defaults.inputUID = MonitorPowerVirtualDevice.micUID
        s.remembered = "usb"
        s.onStop = { [unowned s] in s.defaults.inputUID = "usb" }
        let m = UninstallModel(system: s, dryRun: false)
        m.refresh()
        await m.run()
        XCTAssertFalse(s.calls.contains { $0.hasPrefix("input:") })
        XCTAssertEqual(m.results[1].status, .done("The default input is no longer a MonitorPower device."))
    }

    func testCancelledPasswordPromptStopsEverythingAfterIt() async {
        let s = FakeUninstallSystem()
        s.removal = .cancelled
        let m = UninstallModel(system: s, dryRun: false)
        m.refresh()
        m.options.trashUserData = true
        await m.run()
        XCTAssertEqual(s.calls, ["stop", "driver"])
        XCTAssertTrue(m.halted)
        let driver = m.results.first { $0.step == .removeDriver }!
        XCTAssertEqual(driver.status, .cancelled("You cancelled the password prompt. The driver is still installed."))
        XCTAssertTrue(m.results.drop { $0.step != .removeDriver }.dropFirst().allSatisfy {
            $0.status == .skipped("Not done: the password prompt was cancelled.")
        })
        XCTAssertTrue(m.summary.contains("cancelled the password prompt"))
        m.refresh()
        XCTAssertTrue(m.canRun, "Start over")
    }

    func testDriverFailureStopsLaterStepsAndReportsTheMessage() async {
        let s = FakeUninstallSystem()
        s.removal = .failed("Unexpected bundle identifier 'x'; nothing was changed")
        let m = UninstallModel(system: s, dryRun: false)
        m.refresh()
        await m.run()
        XCTAssertEqual(s.calls, ["stop", "driver"])
        guard case .failed(let msg) = m.results.first(where: { $0.step == .removeDriver })!.status else { return XCTFail() }
        XCTAssertTrue(msg.contains("Unexpected bundle identifier"))
        XCTAssertTrue(m.halted)
    }

    func testTrashFailureIsReportedAndOtherStepsContinue() async {
        let s = FakeUninstallSystem()
        s.failTrash = ["app-settings.json"]
        let m = UninstallModel(system: s, dryRun: false)
        m.refresh()
        await m.run()
        XCTAssertTrue(s.calls.contains("prefs:com.monitorpower.app"))
        XCTAssertEqual(m.results.filter { $0.status.isProblem }.count, 1)
        XCTAssertFalse(m.halted)
        XCTAssertTrue(m.summary.hasPrefix("Some steps did not work"))
    }

    func testDriverAlreadyGoneIsFine() async {
        let s = FakeUninstallSystem()
        s.removal = .notInstalled
        let m = UninstallModel(system: s, dryRun: false)
        m.refresh()
        await m.run()
        XCTAssertEqual(m.results.first { $0.step == .removeDriver }?.status, .done("The driver was already gone."))
        XCTAssertTrue(s.calls.contains("trash:Caches/MonitorPower"))
    }

    func testDryRunCallsNoSideEffects() async {
        let s = FakeUninstallSystem()
        s.defaults = UninstallDefaults(inputUID: MonitorPowerVirtualDevice.micUID, outputUID: MonitorPowerVirtualDevice.outputUID)
        s.loginItem = true
        let m = UninstallModel(system: s, dryRun: true)
        m.refresh()
        m.options.trashUserData = true
        let planned = m.plannedSteps
        await m.run()
        XCTAssertEqual(s.calls, [], "dry run: no stop, no default switch, no driver removal, no trash")
        XCTAssertEqual(m.results.map(\.step), planned)
        XCTAssertTrue(m.results.allSatisfy { $0.status == .wouldDo })
        XCTAssertTrue(m.summary.hasPrefix("Dry run"))
    }

    func testSafeModeAppGivesADryRunModelAndARefusingLiveSystem() async throws {
        let h = try Harness(safeMode: true)
        defer { h.cleanup() }
        let app = AppModel(environment: h.environment)
        let live = LiveUninstallSystem(app: app)
        XCTAssertThrowsError(try live.trash(h.root.appendingPathComponent("nothing")))
        XCTAssertThrowsError(try live.setDefaultInput(uid: "x"))
        XCTAssertThrowsError(try live.setDefaultOutput(uid: "x"))
        XCTAssertThrowsError(try live.resetPreferences(domain: "com.monitorpower.app.tests"))
        XCTAssertThrowsError(try live.unregisterLoginItem())
        let outcome = await live.removeDriver()
        XCTAssertEqual(outcome, .failed("Safe mode: nothing was removed."))
        XCTAssertEqual(live.locations.support, h.root.appendingPathComponent("Support", isDirectory: true))
        XCTAssertEqual(live.locations.caches, [h.paths.autoEqCache], "scratch support dir: the real ~/Library/Caches is not listed")
        XCTAssertNil(live.locations.preferencesFile)
        let m = UninstallSection(app: app)
        _ = m
    }

    // MARK: Privileged command

    func testPrivilegedScriptIsAConstantThatTouchesOnlyTheDriver() {
        let script = UninstallConstants.privilegedDriverRemovalScript
        XCTAssertTrue(script.contains("H=/Library/Audio/Plug-Ins/HAL"))
        XCTAssertTrue(script.contains("D=\"$H/MonitorPowerDevice.driver\""))
        XCTAssertTrue(script.contains("killall coreaudiod"))
        XCTAssertTrue(script.contains("'com.monitorpower.driver'"))
        XCTAssertFalse(script.contains("rm "), "the driver goes to the Trash, never rm")
        XCTAssertFalse(script.contains("launchctl"), "kickstart is not permitted for coreaudiod since macOS 14.4")
        XCTAssertFalse(script.contains("\\("), "no Swift interpolation")
        // Errors exit 0 so their MP-ERROR line reaches the parser (do shell script drops stdout otherwise).
        for line in script.split(separator: "\n") where line.contains("MP-ERROR") {
            XCTAssertTrue(line.contains("exit 0"), String(line))
        }
        // Every mv source is $D or $S.
        for line in script.split(separator: "\n") where line.contains("mv ") {
            XCTAssertTrue(line.contains("mv \"$D\"") || line.contains("mv \"$S\""), String(line))
        }
    }

    func testAppleScriptQuotingAndShellSyntax() throws {
        XCTAssertEqual(UninstallConstants.appleScriptStringLiteral(#"a "b" \c"#), #""a \"b\" \\c""#)
        let src = UninstallConstants.privilegedAppleScript
        XCTAssertTrue(src.hasPrefix("do shell script \""))
        XCTAssertTrue(src.hasSuffix("with administrator privileges"))
        // The embedded shell script parses (`sh -n` only checks syntax; nothing runs).
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-n", "-c", UninstallConstants.privilegedDriverRemovalScript]
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
    }

    func testParseOfRemovalOutput() {
        XCTAssertEqual(DriverRemovalOutcome.parse(exitCode: 1, stdout: "", stderr: "0:180: execution error: User canceled. (-128)\n"), .cancelled)
        XCTAssertEqual(DriverRemovalOutcome.parse(exitCode: 0, stdout: "MP-NOTHING\n", stderr: ""), .notInstalled)
        XCTAssertEqual(DriverRemovalOutcome.parse(exitCode: 0, stdout: "MP-REMOVED /Users/a/.Trash/MonitorPowerDevice.driver.1\nMP-RESTARTED\n", stderr: ""),
                       .removed(trashedAt: "/Users/a/.Trash/MonitorPowerDevice.driver.1", coreAudioRestarted: true))
        // `do shell script` returns CR line endings.
        XCTAssertEqual(DriverRemovalOutcome.parse(exitCode: 0, stdout: "MP-REMOVED /T/x\rMP-RESTARTED\n", stderr: ""),
                       .removed(trashedAt: "/T/x", coreAudioRestarted: true))
        XCTAssertEqual(DriverRemovalOutcome.parse(exitCode: 0, stdout: "MP-ERROR could not find the Trash of the logged-in user; nothing was changed\n", stderr: ""),
                       .failed("Could not find the Trash of the logged-in user; nothing was changed"))
        XCTAssertEqual(DriverRemovalOutcome.parse(exitCode: 0, stdout: "MP-REMOVED-STAGING\nMP-NOT-RESTARTED\n", stderr: ""),
                       .removed(trashedAt: nil, coreAudioRestarted: false))
        XCTAssertEqual(DriverRemovalOutcome.parse(exitCode: 1, stdout: "MP-ERROR symbolic link in place of the driver; nothing was changed\n", stderr: "x"),
                       .failed("Symbolic link in place of the driver; nothing was changed"))
        XCTAssertEqual(DriverRemovalOutcome.parse(exitCode: 0, stdout: "MP-RESTARTED\n", stderr: ""),
                       .failed("The removal command finished without confirming that the driver was removed."))
        XCTAssertEqual(DriverRemovalOutcome.parse(exitCode: 2, stdout: "", stderr: ""), .failed("The removal command failed (exit code 2)."))
    }

    func testPermissionCommandsUseTheBundleID() {
        XCTAssertEqual(UninstallConstants.permissionResetCommands(),
                       ["tccutil reset All com.monitorpower.app", "tccutil reset Microphone com.monitorpower.app",
                        "tccutil reset AudioCapture com.monitorpower.app"])
    }

    // MARK: Sizes (temp directory only)

    func testFileSizesOnATempDirectory() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("T62-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertNil(FileSizes.bytes(at: dir))
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("a/b"), withIntermediateDirectories: true)
        XCTAssertEqual(FileSizes.bytes(at: dir), 0)
        try Data(count: 10_000).write(to: dir.appendingPathComponent("a/b/x.bin"))
        try Data(count: 5_000).write(to: dir.appendingPathComponent("y.json"))
        let total = try XCTUnwrap(FileSizes.bytes(at: dir))
        XCTAssertGreaterThanOrEqual(total, 15_000)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(FileSizes.bytes(at: dir.appendingPathComponent("y.json"))), 5_000)
        XCTAssertEqual(FileSizes.format(0), "empty")
    }
}

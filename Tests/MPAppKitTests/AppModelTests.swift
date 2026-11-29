import Foundation
import MPProfile
import XCTest
@testable import MPAppKit

@MainActor
final class AppModelTests: XCTestCase {
    func testFreshLaunchKeepsEngineOff() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        XCTAssertFalse(app.engineEnabled)
        XCTAssertEqual(h.engine.startCount, 0, "engine must stay off until the user enables it")
        XCTAssertEqual(app.currentOutput?.uid, Devices.speakers.uid)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.paths.settingsFile.path), "launch writes nothing")
    }

    func testFirstEnableShowsIntroBeforeStarting() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        await app.setEngineEnabled(true)
        XCTAssertTrue(app.showFirstRunIntro)
        XCTAssertEqual(h.engine.startCount, 0, "no start (and so no permission prompt) before the explanation")
        app.dismissIntro()
        XCTAssertFalse(app.showFirstRunIntro)
        XCTAssertEqual(h.engine.startCount, 0)

        await app.setEngineEnabled(true)
        await app.acknowledgeIntroAndStart()
        XCTAssertEqual(h.engine.startCount, 1)
        XCTAssertTrue(app.engineEnabled)
        XCTAssertTrue(app.settings.settings.introAcknowledged)
        XCTAssertTrue(app.settings.settings.engineEnabled)
        await waitUntil { app.engineStatus.isRunning }

        // Second time: no intro.
        await app.setEngineEnabled(false)
        XCTAssertEqual(h.engine.stopCount, 1)
        XCTAssertFalse(app.settings.settings.engineEnabled)
        await app.setEngineEnabled(true)
        XCTAssertFalse(app.showFirstRunIntro)
        XCTAssertEqual(h.engine.startCount, 2)
    }

    func testLaunchRestoresEnabledEngine() async throws {
        let h = try Harness(); defer { h.cleanup() }
        do {
            let app = await h.makeApp()
            await app.setEngineEnabled(true)
            await app.acknowledgeIntroAndStart()
            app.shutdown()
            XCTAssertEqual(h.engine.stopCount, 1, "shutdown stops the engine (normal playback restored)")
        }
        let h2 = try Harness(root: h.root)
        let app2 = await h2.makeApp()
        XCTAssertEqual(h2.engine.startCount, 1, "remembered choice restores the engine at launch")
        XCTAssertTrue(app2.engineEnabled)
        XCTAssertFalse(app2.showFirstRunIntro)
    }

    func testPermissionFailureIsMappedAndNotRetriedAtNextLaunch() async throws {
        let h = try Harness(); defer { h.cleanup() }
        h.engine.startFailure = .permissionMissing(status: "denied")
        let app = await h.makeApp()
        await app.acknowledgeIntroAndStart()
        XCTAssertFalse(app.engineEnabled)
        XCTAssertEqual(app.error?.recovery, .openSystemAudioRecordingSettings)
        XCTAssertTrue(app.error?.message.contains("System Audio Recording") == true)
        XCTAssertFalse(app.settings.settings.engineEnabled)

        await app.performRecovery(.openSystemAudioRecordingSettings)
        XCTAssertEqual(h.urls.opened.count, 1)
        XCTAssertTrue(h.urls.opened[0].absoluteString.hasPrefix("x-apple.systempreferences:"))

        h.engine.startFailure = nil
        await app.performRecovery(.retryEngine)
        XCTAssertTrue(app.engineEnabled)
        XCTAssertNil(app.error)
    }

    func testSafeModeNeverStartsEngine() async throws {
        let h = try Harness(safeMode: true); defer { h.cleanup() }
        // Even with a remembered "on" choice.
        try FileManager.default.createDirectory(at: h.paths.support, withIntermediateDirectories: true)
        var s = AppSettings(); s.engineEnabled = true; s.introAcknowledged = true
        try JSONEncoder().encode(s).write(to: h.paths.settingsFile)
        let app = await h.makeApp()
        XCTAssertEqual(h.engine.startCount, 0)
        await app.setEngineEnabled(true)
        XCTAssertEqual(h.engine.startCount, 0)
        XCTAssertEqual(app.error?.title, "Safe mode")
    }

    func testLiveEnvironmentInSafeModeUsesInertServices() {
        let env = AppEnvironment.live(environment: ["MP_APP_SAFE_MODE": "1", "MP_APP_SUPPORT_DIR": NSTemporaryDirectory() + "mp-safe-test"])
        XCTAssertTrue(env.safeMode)
        XCTAssertTrue(env.engine is InertEngine)
        XCTAssertTrue(env.audio is RefusingAudioRunner)
        XCTAssertTrue(env.permissions is NonPromptingPermissions)
        XCTAssertTrue(env.paths.support.path.hasSuffix("mp-safe-test"))
        XCTAssertThrowsError(try env.engine.start())
    }

    func testAssignFromMenuUsesDataSourceScope() async throws {
        let builtIn = DeviceSummary(uid: "BuiltIn", name: "MacBook Speakers", transport: "builtIn", outputChannels: 2,
                                    outputDataSource: "Headphones", isDefaultOutput: true)
        let h = try Harness(devices: [builtIn]); defer { h.cleanup() }
        let app = await h.makeApp()
        let p = try app.save(sampleProfile(name: "Phones", kind: .headphones))
        app.assignToCurrentOutput(p.id)
        XCTAssertEqual(app.activeProfile?.profile?.id, p.id)
        XCTAssertEqual(app.activeProfile?.reason, "Assigned to this output")
        let rule = try XCTUnwrap(app.assignments.assignments.first)
        XCTAssertEqual(rule.match.dataSource, "Headphones")
        XCTAssertEqual(rule.match.deviceUID, "BuiltIn")
        XCTAssertNotNil(app.activePlot)
    }

    func testDeleteMovesProfileToTrashAndDropsAssignments() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let p = try app.save(sampleProfile(), assignTo: Devices.speakers.outputIdentity)
        app.updateAssignments { $0.defaultProfileID = p.id }
        try app.deleteProfile(id: p.id)
        XCTAssertEqual(h.trash.trashed.map(\.lastPathComponent), ["\(p.id.uuidString).json"])
        XCTAssertTrue(app.profiles.isEmpty)
        XCTAssertTrue(app.assignments.assignments.isEmpty)
        XCTAssertNil(app.assignments.defaultProfileID)
    }

    func testBypassGoesToEngine() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        await app.acknowledgeIntroAndStart()
        app.bypass = true
        XCTAssertTrue(h.engine.bypass)
        await waitUntil { app.engineStatus.bypassed }
    }

    func testCorruptSettingsFallBackToDefaults() async throws {
        let h = try Harness(); defer { h.cleanup() }
        try FileManager.default.createDirectory(at: h.paths.support, withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: h.paths.settingsFile)
        let app = await h.makeApp()
        XCTAssertFalse(app.engineEnabled)
        XCTAssertNotNil(app.settings.loadProblem)
        XCTAssertTrue(app.profileIssues.contains { $0.contains("Settings file unreadable") })
    }
}

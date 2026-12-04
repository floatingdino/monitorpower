import Foundation
import MPProfile
import XCTest
@testable import MPAppKit

@MainActor
final class AppModelTests: XCTestCase {
    func testFreshLaunchShowsIntroAndKeepsEngineOff() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        XCTAssertFalse(app.engineEnabled)
        XCTAssertEqual(h.engine.startCount, 0, "engine must stay off until the explanation is acknowledged")
        XCTAssertTrue(app.showFirstRunIntro, "T53: the menu opens on the explanation (no switch to find first)")
        XCTAssertFalse(app.isCorrecting)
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
        await waitUntil { app.engineStatus.isRunning }

        // Second time: no intro.
        await app.setEngineEnabled(false)
        XCTAssertEqual(h.engine.stopCount, 1)
        await app.setEngineEnabled(true)
        XCTAssertFalse(app.showFirstRunIntro)
        XCTAssertEqual(h.engine.startCount, 2)
    }

    func testLaunchAlwaysStartsEngineOnceIntroAcknowledged() async throws {
        let h = try Harness(); defer { h.cleanup() }
        do {
            let app = await h.makeApp()
            await app.acknowledgeIntroAndStart()
            app.shutdown()
            XCTAssertEqual(h.engine.stopCount, 1, "shutdown stops the engine (normal playback restored)")
        }
        // T53: no master on/off — even a persisted "off" from an older version doesn't keep it off.
        SettingsStore(url: h.paths.settingsFile).update { $0.engineEnabled = false }
        let h2 = try Harness(root: h.root)
        let app2 = await h2.makeApp()
        XCTAssertEqual(h2.engine.startCount, 1, "the engine starts at every launch")
        XCTAssertTrue(app2.engineEnabled)
        XCTAssertTrue(app2.isCorrecting)
        XCTAssertFalse(app2.showFirstRunIntro)
    }

    func testLaunchStartsEvenAfterAFailedStartLastTime() async throws {
        let h = try Harness(); defer { h.cleanup() }
        h.engine.startFailure = .other("boom")
        do {
            let app = await h.makeApp()
            await app.acknowledgeIntroAndStart()
            XCTAssertFalse(app.engineEnabled)
            XCTAssertEqual(app.error?.recovery, .retryEngine, "a failed start shows its error with a retry")
        }
        let h2 = try Harness(root: h.root)
        let app2 = await h2.makeApp()
        XCTAssertEqual(h2.engine.startCount, 1)
        XCTAssertTrue(app2.engineEnabled)
    }

    func testSwitchIsTheBypass() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        // Off before anything runs: nothing to do, nothing started.
        await app.setCorrected(false)
        XCTAssertEqual(h.engine.startCount, 0)
        // First "on" shows the explanation instead of starting.
        await app.setCorrected(true)
        XCTAssertTrue(app.showFirstRunIntro)
        XCTAssertEqual(h.engine.startCount, 0)
        await app.acknowledgeIntroAndStart()
        await waitUntil { app.engineStatus.isRunning }
        XCTAssertTrue(app.isCorrecting)

        await app.setCorrected(false)
        XCTAssertTrue(h.engine.bypass, "off = bypass")
        XCTAssertFalse(app.isCorrecting)
        XCTAssertEqual(h.engine.stopCount, 0, "off never stops the engine")
        XCTAssertTrue(app.engineEnabled)

        await app.setCorrected(true)
        XCTAssertFalse(h.engine.bypass)
        XCTAssertTrue(app.isCorrecting)
        XCTAssertEqual(h.engine.startCount, 1, "already running: no restart")
    }

    func testSwitchOnRetriesAFailedEngine() async throws {
        let h = try Harness(); defer { h.cleanup() }
        h.engine.startFailure = .other("boom")
        let app = await h.makeApp()
        await app.acknowledgeIntroAndStart()
        XCTAssertFalse(app.isCorrecting)
        XCTAssertNotNil(app.error)
        h.engine.startFailure = nil
        await app.setCorrected(true)
        XCTAssertEqual(h.engine.startCount, 2)
        XCTAssertTrue(app.isCorrecting)
        XCTAssertNil(app.error)
    }

    func testEmptyStateWhenOutputHasNoProfile() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        XCTAssertFalse(app.showsEmptyState, "the first-run explanation comes first")
        app.dismissIntro()
        XCTAssertTrue(app.showsEmptyState)
        app.error = UserFacingError(title: "x", message: "y")
        XCTAssertFalse(app.showsEmptyState, "an error (with its fix) comes first")
        app.error = nil
        let p = try app.save(sampleProfile(), assignTo: Devices.speakers.outputIdentity)
        XCTAssertEqual(app.activeProfile?.profile?.id, p.id)
        XCTAssertFalse(app.showsEmptyState)
        app.assignToCurrentOutput(nil)
        XCTAssertTrue(app.showsEmptyState)
    }

    func testPermissionFailureIsMappedAndRetryable() async throws {
        let h = try Harness(); defer { h.cleanup() }
        h.engine.startFailure = .permissionMissing(status: "denied")
        let app = await h.makeApp()
        await app.acknowledgeIntroAndStart()
        XCTAssertFalse(app.engineEnabled)
        XCTAssertEqual(app.error?.recovery, .openSystemAudioRecordingSettings)
        XCTAssertTrue(app.error?.message.contains("System Audio Recording") == true)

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
        XCTAssertFalse(app.showFirstRunIntro)
        await app.setEngineEnabled(true)
        XCTAssertEqual(h.engine.startCount, 0)
        XCTAssertEqual(app.error?.title, "Safe mode")
        await app.setCorrected(true)
        XCTAssertEqual(h.engine.startCount, 0)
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

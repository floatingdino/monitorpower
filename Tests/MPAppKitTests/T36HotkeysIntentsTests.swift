import AppIntents
import Carbon.HIToolbox
import Foundation
import MPProfile
import XCTest
@testable import MPAppKit

/// Records registrations instead of calling Carbon; `fire` simulates a key press.
@MainActor
final class FakeHotkeyRegistrar: HotkeyRegistering {
    private(set) var registered: [UInt32: KeyCombo] = [:]
    private var handlers: [UInt32: @MainActor () -> Void] = [:]
    /// Combos "owned by another app".
    var taken: Set<KeyCombo> = []
    private(set) var registerCalls = 0

    func register(_ combo: KeyCombo, id: UInt32, handler: @escaping @MainActor () -> Void) throws(HotkeyRegistrationError) {
        registerCalls += 1
        if taken.contains(combo) { throw .alreadyInUse }
        registered[id] = combo
        handlers[id] = handler
    }

    func unregister(id: UInt32) { registered[id] = nil; handlers[id] = nil }
    func unregisterAll() { registered = [:]; handlers = [:] }

    func fire(_ combo: KeyCombo) {
        for (id, c) in registered where c == combo { handlers[id]?() }
    }
}

private let cmdOptB = KeyCombo(keyCode: UInt32(kVK_ANSI_B), modifiers: UInt32(cmdKey | optionKey))
private let ctrlOptC = KeyCombo(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(controlKey | optionKey))
private let ctrlOptN = KeyCombo(keyCode: UInt32(kVK_ANSI_N), modifiers: UInt32(controlKey | optionKey))

// MARK: - Key combos

final class KeyComboTests: XCTestCase {
    func testDisplayStringUsesAppleModifierOrder() {
        let all = KeyCombo(keyCode: UInt32(kVK_ANSI_M), modifiers: UInt32(cmdKey | shiftKey | optionKey | controlKey))
        XCTAssertEqual(all.displayString, "⌃⌥⇧⌘M")
        XCTAssertEqual(cmdOptB.displayString, "⌥⌘B")
        XCTAssertEqual(KeyCombo(keyCode: UInt32(kVK_F5), modifiers: 0).displayString, "F5")
        XCTAssertEqual(KeyCombo(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey)).displayString, "⌃Space")
        XCTAssertEqual(KeyCombo(keyCode: UInt32(kVK_LeftArrow), modifiers: UInt32(cmdKey)).displayString, "⌘←")
        XCTAssertEqual(KeyCombo(keyCode: UInt32(kVK_ANSI_Keypad1), modifiers: UInt32(cmdKey)).displayString, "⌘Keypad 1")
        XCTAssertEqual(KeyCombo(keyCode: 0xEE, modifiers: UInt32(cmdKey)).displayString, "⌘Key 238")
    }

    func testAccessibilityLabel() {
        XCTAssertEqual(cmdOptB.accessibilityLabel, "Option Command B")
        XCTAssertEqual(KeyCombo(keyCode: UInt32(kVK_UpArrow), modifiers: UInt32(controlKey)).accessibilityLabel, "Control Up Arrow")
    }

    func testFromAppKitFlagsAndMaskingStrayBits() {
        let c = KeyCombo(keyCode: UInt16(kVK_ANSI_A), flags: [.command, .shift, .capsLock])
        XCTAssertEqual(c.modifiers, UInt32(cmdKey | shiftKey))
        XCTAssertEqual(KeyCombo(keyCode: 1, modifiers: UInt32(cmdKey) | UInt32(alphaLock)).modifiers, UInt32(cmdKey))
    }

    func testValidation() {
        XCTAssertNil(cmdOptB.validationProblem)
        XCTAssertNil(KeyCombo(keyCode: UInt32(kVK_F13), modifiers: 0).validationProblem, "F-keys may be used alone")
        XCTAssertNotNil(KeyCombo(keyCode: UInt32(kVK_ANSI_A), modifiers: 0).validationProblem)
        XCTAssertNotNil(KeyCombo(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(shiftKey)).validationProblem, "Shift alone steals typing")
        XCTAssertNotNil(KeyCombo(keyCode: UInt32(kVK_Command), modifiers: UInt32(cmdKey)).validationProblem)
    }

    func testCodableRoundTrip() throws {
        let data = try JSONEncoder().encode(cmdOptB)
        XCTAssertEqual(try JSONDecoder().decode(KeyCombo.self, from: data), cmdOptB)
    }
}

// MARK: - Hotkey model

@MainActor
final class HotkeyModelTests: XCTestCase {
    private func makeModel(_ h: Harness, registrar: FakeHotkeyRegistrar, log: @escaping @MainActor (HotkeyAction) -> Void = { _ in }) -> HotkeyModel {
        HotkeyModel(settings: SettingsStore(url: h.paths.settingsFile), registrar: registrar, perform: log)
    }

    func testNoDefaultsAndNothingRegistered() throws {
        let h = try Harness(); defer { h.cleanup() }
        let reg = FakeHotkeyRegistrar()
        let m = makeModel(h, registrar: reg)
        m.start()
        XCTAssertTrue(m.combos.isEmpty)
        XCTAssertEqual(reg.registerCalls, 0)
        XCTAssertTrue(AppSettings().hotkeys.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.paths.settingsFile.path), "starting writes nothing")
    }

    func testAssignClearAndPersistence() throws {
        let h = try Harness(); defer { h.cleanup() }
        let reg = FakeHotkeyRegistrar()
        let m = makeModel(h, registrar: reg)
        m.start()
        XCTAssertEqual(m.assign(cmdOptB, to: .toggleBypass), .assigned)
        XCTAssertEqual(m.assign(ctrlOptC, to: .toggleCorrection), .assigned)
        XCTAssertEqual(reg.registered[HotkeyAction.toggleBypass.hotKeyID], cmdOptB)
        XCTAssertEqual(m.combo(for: .toggleBypass), cmdOptB)

        // Survives a restart (fresh store + model reading the same file), and is registered again on start.
        let reg2 = FakeHotkeyRegistrar()
        let m2 = makeModel(h, registrar: reg2)
        XCTAssertEqual(m2.combos, [.toggleBypass: cmdOptB, .toggleCorrection: ctrlOptC])
        XCTAssertTrue(reg2.registered.isEmpty, "nothing registered before start()")
        m2.start()
        XCTAssertEqual(reg2.registered.count, 2)

        m2.clear(.toggleBypass)
        XCTAssertNil(m2.combo(for: .toggleBypass))
        XCTAssertNil(reg2.registered[HotkeyAction.toggleBypass.hotKeyID])
        XCTAssertEqual(SettingsStore(url: h.paths.settingsFile).settings.hotkeys, ["toggleCorrection": ctrlOptC])
    }

    func testReassigningReplacesRegistration() throws {
        let h = try Harness(); defer { h.cleanup() }
        let reg = FakeHotkeyRegistrar()
        let m = makeModel(h, registrar: reg)
        m.start()
        m.assign(cmdOptB, to: .nextProfile)
        m.assign(ctrlOptN, to: .nextProfile)
        XCTAssertEqual(reg.registered, [HotkeyAction.nextProfile.hotKeyID: ctrlOptN])
    }

    func testConflictBetweenActionsIsRejected() throws {
        let h = try Harness(); defer { h.cleanup() }
        let reg = FakeHotkeyRegistrar()
        let m = makeModel(h, registrar: reg)
        m.start()
        m.assign(cmdOptB, to: .toggleCorrection)
        let r = m.assign(cmdOptB, to: .toggleBypass)
        XCTAssertEqual(r, .conflict(.toggleCorrection))
        XCTAssertNil(m.combo(for: .toggleBypass))
        XCTAssertEqual(HotkeyModel.message(for: r), "Already used for “Correction on/off (bypass)”. Clear it there first.")
        XCTAssertEqual(m.assign(cmdOptB, to: .toggleCorrection), .assigned, "same action, same combo is not a conflict")
        XCTAssertEqual(m.conflict(for: cmdOptB, excluding: .nextProfile), .toggleCorrection)
    }

    func testInvalidAndUnavailableAreNotSaved() throws {
        let h = try Harness(); defer { h.cleanup() }
        let reg = FakeHotkeyRegistrar()
        reg.taken = [ctrlOptN]
        let m = makeModel(h, registrar: reg)
        m.start()
        if case .invalid = m.assign(KeyCombo(keyCode: UInt32(kVK_ANSI_A), modifiers: 0), to: .nextProfile) {} else { XCTFail("expected invalid") }
        m.assign(cmdOptB, to: .nextProfile)
        XCTAssertEqual(m.assign(ctrlOptN, to: .nextProfile), .unavailable(HotkeyRegistrationError.alreadyInUse.message))
        XCTAssertEqual(m.combo(for: .nextProfile), cmdOptB, "previous shortcut kept")
        XCTAssertEqual(reg.registered[HotkeyAction.nextProfile.hotKeyID], cmdOptB, "previous shortcut re-registered")
    }

    func testSavedComboTakenAtStartIsReported() throws {
        let h = try Harness(); defer { h.cleanup() }
        let m = makeModel(h, registrar: FakeHotkeyRegistrar())
        m.start()
        m.assign(cmdOptB, to: .toggleBypass)
        let reg = FakeHotkeyRegistrar()
        reg.taken = [cmdOptB]
        let m2 = makeModel(h, registrar: reg)
        m2.start()
        XCTAssertEqual(m2.problems[.toggleBypass], HotkeyRegistrationError.alreadyInUse.message)
        XCTAssertEqual(m2.combo(for: .toggleBypass), cmdOptB, "kept so it works again when the other app lets go")
    }

    func testSuspendResumeForRecording() throws {
        let h = try Harness(); defer { h.cleanup() }
        let reg = FakeHotkeyRegistrar()
        let m = makeModel(h, registrar: reg)
        m.start()
        m.assign(cmdOptB, to: .toggleBypass)
        m.suspend()
        XCTAssertTrue(reg.registered.isEmpty, "recorder must receive the keys")
        XCTAssertEqual(m.assign(ctrlOptC, to: .toggleCorrection), .assigned)
        XCTAssertTrue(reg.registered.isEmpty)
        m.resume()
        XCTAssertEqual(reg.registered.count, 2)
        m.stop()
        XCTAssertTrue(reg.registered.isEmpty)
    }

    func testDecodeDropsUnknownInvalidAndDuplicates() {
        let raw: [String: KeyCombo] = [
            "toggleCorrection": cmdOptB, "toggleBypass": cmdOptB, "bogus": ctrlOptC,
            "nextProfile": KeyCombo(keyCode: UInt32(kVK_ANSI_A), modifiers: 0),
        ]
        XCTAssertEqual(HotkeyModel.decode(raw), [.toggleCorrection: cmdOptB])
    }

    func testSettingsDecodeWithoutHotkeysKey() throws {
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"engineEnabled": true}"#.utf8))
        XCTAssertTrue(s.hotkeys.isEmpty)
        XCTAssertTrue(s.engineEnabled)
    }

    func testFiringDispatchesTheAction() throws {
        let h = try Harness(); defer { h.cleanup() }
        let reg = FakeHotkeyRegistrar()
        var fired: [HotkeyAction] = []
        let m = makeModel(h, registrar: reg) { fired.append($0) }
        m.start()
        m.assign(cmdOptB, to: .toggleBypass)
        m.assign(ctrlOptN, to: .nextProfile)
        reg.fire(cmdOptB)
        reg.fire(ctrlOptN)
        reg.fire(ctrlOptC) // unassigned
        XCTAssertEqual(fired, [.toggleBypass, .nextProfile])
    }

    /// End to end through the production wiring: fake key press → AppModel.
    func testFiringActsOnTheAppModel() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        app.settings.update { $0.introAcknowledged = true }
        let a = try app.save(sampleProfile(name: "A"))
        let b = try app.save(sampleProfile(name: "B"))
        let reg = FakeHotkeyRegistrar()
        let m = HotkeyModel(app: app, registrar: reg)
        m.start()
        m.assign(ctrlOptC, to: .toggleCorrection)
        m.assign(cmdOptB, to: .toggleBypass)
        m.assign(ctrlOptN, to: .nextProfile)

        reg.fire(ctrlOptC)
        await waitUntil { app.engineStatus.isRunning }
        XCTAssertTrue(app.engineEnabled)

        reg.fire(cmdOptB)
        await waitUntil { app.bypass }

        let order = app.profiles.map(\.id)
        XCTAssertEqual(Set(order), [a.id, b.id])
        reg.fire(ctrlOptN)
        await waitUntil { app.activeProfile?.profile?.id == order[0] }
        reg.fire(ctrlOptN)
        await waitUntil { app.activeProfile?.profile?.id == order[1] }
        reg.fire(ctrlOptN)
        await waitUntil { app.activeProfile?.profile?.id == order[0] }

        // T53: "correction on/off" is the bypass — it never stops the engine.
        XCTAssertTrue(app.bypass)
        reg.fire(ctrlOptC)
        await waitUntil { !app.bypass }
        XCTAssertTrue(app.isCorrecting)
        reg.fire(ctrlOptC)
        await waitUntil { app.bypass }
        XCTAssertTrue(app.engineEnabled)
        XCTAssertEqual(h.engine.stopCount, 0)
        XCTAssertEqual(h.engine.startCount, 1)
    }

    func testCorrectionShortcutBeforeFirstRunQueuesTheIntro() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        await app.perform(.toggleCorrection)
        XCTAssertTrue(app.showFirstRunIntro)
        XCTAssertEqual(h.engine.startCount, 0, "a key press never triggers the permission prompt by itself")
        XCTAssertNil(app.error)
    }

    func testBypassShortcutWhileOffShowsAnError() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        await app.perform(.toggleBypass)
        XCTAssertEqual(app.error?.message, AppControlError.correctionOff.message)
        XCTAssertFalse(app.bypass)
    }
}

// MARK: - App Intents

@MainActor
final class AppIntentTests: XCTestCase {
    override func tearDown() async throws {
        IntentAppBridge.reset()
    }

    private func launchedApp(_ h: Harness, introAcknowledged: Bool = true) async -> AppModel {
        let app = await h.makeApp()
        if introAcknowledged { app.settings.update { $0.introAcknowledged = true } }
        IntentAppBridge.register(app)
        IntentAppBridge.markReady()
        return app
    }

    func testBridgeTimesOutWithoutApp() async {
        IntentAppBridge.reset()
        do {
            _ = try await IntentAppBridge.app(timeout: .milliseconds(100))
            XCTFail("expected appNotReady")
        } catch {
            XCTAssertEqual(error, .appNotReady)
        }
    }

    func testBridgeWaitsForLaunch() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp(launch: false)
        IntentAppBridge.register(app)
        Task { @MainActor in
            await app.launch()
            IntentAppBridge.markReady()
        }
        let got = try await IntentAppBridge.app(timeout: .seconds(3))
        XCTAssertTrue(got === app)
    }

    func testToggleAndSetCorrection() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await launchedApp(h)
        _ = try await ToggleCorrectionIntent().perform()
        XCTAssertTrue(app.engineEnabled)
        XCTAssertEqual(h.engine.startCount, 1)
        _ = try await SetCorrectionIntent(enabled: true).perform()
        XCTAssertEqual(h.engine.startCount, 1, "already on: no restart")
        // T53: off = bypassed; the engine keeps running (identifiers unchanged, so saved shortcuts keep working).
        _ = try await SetCorrectionIntent(enabled: false).perform()
        XCTAssertTrue(app.engineEnabled)
        XCTAssertTrue(app.bypass)
        XCTAssertFalse(app.isCorrecting)
        XCTAssertEqual(h.engine.stopCount, 0)
        _ = try await ToggleCorrectionIntent().perform()
        XCTAssertFalse(app.bypass)
        XCTAssertTrue(app.isCorrecting)
        XCTAssertEqual(h.engine.startCount, 1)
    }

    func testCorrectionOnRestartsAFailedEngine() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await launchedApp(h)
        h.engine.startFailure = .other("boom")
        _ = try? await SetCorrectionIntent(enabled: true).perform()
        XCTAssertFalse(app.engineEnabled)
        h.engine.startFailure = nil
        _ = try await SetCorrectionIntent(enabled: true).perform()
        XCTAssertTrue(app.engineEnabled)
        XCTAssertEqual(h.engine.startCount, 2)
    }

    func testCorrectionBeforeFirstRunFailsWithoutPrompting() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await launchedApp(h, introAcknowledged: false)
        do {
            _ = try await SetCorrectionIntent(enabled: true).perform()
            XCTFail("expected needsFirstRun")
        } catch let e as AppControlError {
            XCTAssertEqual(e, .needsFirstRun)
        }
        XCTAssertEqual(h.engine.startCount, 0)
        XCTAssertTrue(app.showFirstRunIntro, "unchanged: launch already queued the explanation for the menu")
    }

    func testStartFailureIsReported() async throws {
        let h = try Harness(); defer { h.cleanup() }
        h.engine.startFailure = .permissionMissing(status: "denied")
        let app = await launchedApp(h)
        do {
            _ = try await ToggleCorrectionIntent().perform()
            XCTFail("expected couldNotStart")
        } catch let e as AppControlError {
            guard case .couldNotStart = e else { return XCTFail("got \(e)") }
        }
        XCTAssertFalse(app.engineEnabled)
    }

    func testSafeModeRefuses() async throws {
        let h = try Harness(safeMode: true); defer { h.cleanup() }
        _ = await launchedApp(h)
        do {
            _ = try await SetCorrectionIntent(enabled: true).perform()
            XCTFail("expected safeMode")
        } catch let e as AppControlError {
            XCTAssertEqual(e, .safeMode)
        }
    }

    func testToggleBypass() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await launchedApp(h)
        do {
            _ = try await ToggleBypassIntent().perform()
            XCTFail("bypass needs running correction")
        } catch let e as AppControlError {
            XCTAssertEqual(e, .correctionOff)
        }
        try await app.setCorrection(true)
        await waitUntil { app.engineStatus.isRunning }
        _ = try await ToggleBypassIntent().perform()
        XCTAssertTrue(app.bypass)
        XCTAssertTrue(h.engine.bypass)
        _ = try await ToggleBypassIntent().perform()
        XCTAssertFalse(app.bypass)
    }

    func testSetAndGetProfile() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await launchedApp(h)
        let p = try app.save(sampleProfile(name: "Desk monitors"))
        XCTAssertNil(app.activeProfile?.profile)

        _ = try await SetProfileIntent(profile: ProfileEntity(profile: p)).perform()
        XCTAssertEqual(app.activeProfile?.profile?.id, p.id)

        XCTAssertEqual(try app.selectProfileForCurrentOutput(id: p.id).name, "Desk monitors")
        _ = try await GetCurrentProfileIntent().perform()

        do {
            _ = try await SetProfileIntent(profile: ProfileEntity(id: UUID(), name: "Gone")).perform()
            XCTFail("expected profileNotFound")
        } catch let e as AppControlError {
            XCTAssertEqual(e, .profileNotFound)
        }
    }

    func testGetCurrentProfileWithNone() async throws {
        let h = try Harness(); defer { h.cleanup() }
        _ = await launchedApp(h)
        _ = try await GetCurrentProfileIntent().perform() // returns nil without throwing
    }

    func testNextProfileOrder() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await launchedApp(h)
        XCTAssertNil(app.nextProfile(after: nil))
        XCTAssertThrowsError(try app.selectNextProfile())
        _ = try app.save(sampleProfile(name: "One"))
        _ = try app.save(sampleProfile(name: "Two"))
        let ids = app.profiles.map(\.id)
        XCTAssertEqual(app.nextProfile(after: nil)?.id, ids[0])
        XCTAssertEqual(app.nextProfile(after: ids[0])?.id, ids[1])
        XCTAssertEqual(app.nextProfile(after: ids[1])?.id, ids[0])
        XCTAssertEqual(app.nextProfile(after: UUID())?.id, ids[0], "unknown current → first")
    }

    func testEntityQuery() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await launchedApp(h)
        let a = try app.save(sampleProfile(name: "Studio Monitors"))
        let b = try app.save(sampleProfile(name: "Headphones (HD 600)", kind: .headphones))
        let q = ProfileEntityQuery()

        let suggested = try await q.suggestedEntities()
        XCTAssertEqual(Set(suggested.map(\.id)), [a.id, b.id])
        let byID = try await q.entities(for: [b.id, UUID(), a.id])
        XCTAssertEqual(byID.map(\.id), [b.id, a.id], "order kept, unknown dropped")
        let hd = try await q.entities(matching: "hd 6")
        XCTAssertEqual(hd.map(\.id), [b.id])
        let blank = try await q.entities(matching: "  ")
        XCTAssertEqual(blank.count, 2)
        let none = try await q.entities(matching: "nothing")
        XCTAssertEqual(none.count, 0)

        // Pure helpers.
        let all = [ProfileEntity(id: a.id, name: "Café"), ProfileEntity(id: b.id, name: "Room")]
        XCTAssertEqual(ProfileEntityQuery.entities(matching: "cafe", in: all).map(\.id), [a.id], "diacritic-insensitive")
        XCTAssertEqual(ProfileEntity(profile: a).name, "Studio Monitors")
    }

    func testEntityQueryWithoutAppReturnsEmpty() async {
        IntentAppBridge.reset()
        let r = await IntentAppBridge.profilesIfAvailable(timeout: .milliseconds(50))
        XCTAssertNil(r)
    }

    func testErrorMessagesAreUserFacing() {
        XCTAssertEqual(AppControlError.correctionOff.localizedDescription, AppControlError.correctionOff.message)
        XCTAssertFalse(String(localized: AppControlError.needsFirstRun.localizedStringResource).isEmpty)
    }
}

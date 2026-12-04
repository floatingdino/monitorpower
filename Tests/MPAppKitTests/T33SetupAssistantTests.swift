import Foundation
import MPAudio
import XCTest
@testable import MPAppKit

/// Permission fake that records every call, so tests can prove the assistant never prompts.
final class RecordingPermissions: PermissionProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var _mic: PermissionState
    private var _system: PermissionState
    private(set) var readCount = 0
    private(set) var requestCount = 0

    init(mic: PermissionState = .granted, system: PermissionState = .granted) { _mic = mic; _system = system }

    func set(mic: PermissionState? = nil, system: PermissionState? = nil) {
        lock.withLock { if let mic { _mic = mic }; if let system { _system = system } }
    }
    func microphone() -> PermissionState { lock.withLock { readCount += 1; return _mic } }
    func systemAudioRecording() -> PermissionState { lock.withLock { readCount += 1; return _system } }
    func requestMicrophone() async -> Bool { lock.withLock { requestCount += 1 }; return true }
    var requests: Int { lock.withLock { requestCount } }
}

struct FakeConditions: DeviceConditionProviding {
    var hogged: [String: HogModeOwner] = [:]
    func hogModeOwner(uid: String) -> HogModeOwner? { hogged[uid] }
}

@MainActor
final class T33SetupAssistantTests: XCTestCase {
    typealias M = SetupAssistantModel

    private func makeApp(_ h: Harness, permissions: RecordingPermissions) async -> AppModel {
        var env = h.environment
        env.permissions = permissions
        let app = AppModel(environment: env)
        await app.launch()
        return app
    }

    private func item(_ m: M, _ kind: M.ReadinessItem.Kind) -> M.ReadinessItem {
        m.readiness.first { $0.kind == kind }!
    }

    private func importCal(_ app: AppModel, root: URL, for inputUID: String) throws -> MicCalEntry {
        let url = root.appendingPathComponent("EMM-6 9999.txt")
        try "*1000Hz\t-39.3\n20\t-1.8\n100\t0.3\n1000\t0.0\n8000\t2.3\n20000\t0.8\n".write(to: url, atomically: true, encoding: .utf8)
        let e = try app.micCals.importFile(url)
        app.assignMicCalibration(e.id, toInputUID: inputUID)
        return e
    }

    // MARK: Routing

    func testRoutingForEveryAnswerCombination() {
        let expected: [(M.Subject?, M.MicAnswer?, M.Destination?)] = [
            (.speakers, .micWithCalibration, .measure),
            (.speakers, .micWithoutCalibration, .measure),
            (.speakers, .noMic, .noMicSpeakers),
            (.speakers, nil, .noMicSpeakers),
            (.headphones, .micWithCalibration, .headphoneLibrary),
            (.headphones, .micWithoutCalibration, .headphoneLibrary),
            (.headphones, .noMic, .noMicHeadphones),
            (.headphones, nil, .headphoneLibrary),
            (nil, .micWithCalibration, nil),
            (nil, nil, nil),
        ]
        for (s, mic, d) in expected {
            XCTAssertEqual(M.Destination.route(subject: s, mic: mic), d, "\(String(describing: s)) / \(String(describing: mic))")
        }
        XCTAssertEqual(M.Destination.measure.windowID, WindowID.wizard)
        XCTAssertEqual(M.Destination.headphoneLibrary.windowID, WindowID.headphones)
        XCTAssertEqual(M.Destination.noMicHeadphones.windowID, WindowID.headphones)
        XCTAssertNil(M.Destination.noMicSpeakers.windowID)
    }

    func testStepsNeedAnswersAndPrimaryActionOpensTheRoute() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await makeApp(h, permissions: RecordingPermissions())
        for (subject, mic, window) in [(M.Subject.speakers, M.MicAnswer.micWithCalibration, Optional(WindowID.wizard)),
                                       (.speakers, .noMic, nil), (.headphones, .micWithoutCalibration, WindowID.headphones),
                                       (.headphones, .noMic, WindowID.headphones)] {
            let m = app.makeSetupAssistant(conditions: FakeConditions())
            XCTAssertEqual(m.step, .subject)
            XCTAssertFalse(m.canAdvance)
            m.next()
            XCTAssertEqual(m.step, .subject, "Next without an answer does nothing")
            m.subject = subject
            m.next()
            XCTAssertEqual(m.step, .microphone)
            XCTAssertFalse(m.canAdvance)
            m.micAnswer = mic
            m.next()
            XCTAssertEqual(m.step, .output)
            XCTAssertEqual(m.outputUID, Devices.speakers.uid, "the default output is preselected")
            m.next()
            XCTAssertEqual(m.step, .summary)
            m.back()
            XCTAssertEqual(m.step, .output)
            m.goTo(.summary)
            XCTAssertEqual(m.step, .summary)
            XCTAssertEqual(m.performPrimaryAction(), window)
            XCTAssertTrue(m.isFinished)
        }
    }

    /// T54: the menu's empty state opens the assistant; both routes are one click away on the first step.
    func testShortcutRoutesOpenMeasureOrHeadphones() async throws {
        let h = try Harness(devices: [Devices.speakers, Devices.builtInSpeakers]); defer { h.cleanup() }
        let app = await makeApp(h, permissions: RecordingPermissions())
        let speakers = app.makeSetupAssistant(conditions: FakeConditions())
        XCTAssertEqual(speakers.step, .subject)
        XCTAssertEqual(speakers.takeShortcut(.speakers), WindowID.wizard)
        XCTAssertTrue(speakers.isFinished)
        XCTAssertFalse(app.setupAssistantShouldAutoShow)
        XCTAssertEqual(app.settings.settings.lastMeasurementOutputUID, Devices.speakers.uid, "the default output is preselected")
        let phones = app.makeSetupAssistant(conditions: FakeConditions())
        XCTAssertEqual(phones.takeShortcut(.headphones), WindowID.headphones)
        XCTAssertTrue(phones.isFinished)
        XCTAssertEqual(M.routeTitle(.speakers), "Measure speakers")
        XCTAssertEqual(M.routeTitle(.headphones), "Find headphones")
        XCTAssertEqual(h.engine.startCount, 0)
        XCTAssertEqual(h.audio.callCount, 0)
    }

    func testMeasureRoutePreselectsTheWizardDevices() async throws {
        let h = try Harness(devices: [Devices.speakers, Devices.otherRateMic, Devices.builtInSpeakers]); defer { h.cleanup() }
        let app = await makeApp(h, permissions: RecordingPermissions())
        let m = app.makeSetupAssistant(conditions: FakeConditions())
        m.subject = .speakers
        m.micAnswer = .micWithCalibration
        XCTAssertEqual(m.inputUID, Devices.speakers.uid, "default input preselected once the user has a mic")
        m.inputUID = Devices.otherRateMic.uid
        m.outputUID = Devices.builtInSpeakers.uid
        m.goTo(.summary)
        XCTAssertEqual(m.performPrimaryAction(), WindowID.wizard)
        XCTAssertEqual(app.settings.settings.lastMeasurementOutputUID, Devices.builtInSpeakers.uid)
        XCTAssertEqual(app.settings.settings.lastMeasurementInputUID, Devices.otherRateMic.uid)
        let wizard = app.makeWizard()
        XCTAssertEqual(wizard.outputUID, Devices.builtInSpeakers.uid)
        XCTAssertEqual(wizard.inputUID, Devices.otherRateMic.uid)
    }

    // MARK: Checklist

    func testSystemAudioRecordingStates() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let perms = RecordingPermissions()
        let app = await makeApp(h, permissions: perms)
        let m = app.makeSetupAssistant(conditions: FakeConditions())
        let cases: [(PermissionState, M.ReadinessItem.State, RecoveryAction?)] = [
            (.granted, .ok, nil), (.denied, .problem, .openSystemAudioRecordingSettings),
            (.notDetermined, .warning, nil), (.unknown, .unknown, .openSystemAudioRecordingSettings),
        ]
        for (perm, state, action) in cases {
            perms.set(system: perm)
            m.refresh()
            let i = item(m, .systemAudioRecording)
            XCTAssertEqual(i.state, state, "\(perm)")
            XCTAssertEqual(i.action, action, "\(perm)")
            if state != .ok { XCTAssertNotNil(i.fix, "\(perm) has a one-line fix") }
        }
        // Unknown (release builds) is reported honestly, not as granted or denied.
        perms.set(system: .unknown); m.refresh()
        XCTAssertTrue(item(m, .systemAudioRecording).detail.contains("Can't be checked"))
        XCTAssertFalse(m.allReady)
    }

    func testMicrophonePermissionOnlyMattersForMeasuring() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let perms = RecordingPermissions(mic: .denied)
        let app = await makeApp(h, permissions: perms)
        let m = app.makeSetupAssistant(conditions: FakeConditions())
        m.subject = .headphones
        m.micAnswer = .noMic
        XCTAssertEqual(item(m, .microphone).state, .notNeeded)
        XCTAssertEqual(item(m, .sampleRate).state, .notNeeded)
        XCTAssertEqual(item(m, .micCalibration).state, .notNeeded)
        m.subject = .speakers
        XCTAssertEqual(item(m, .microphone).state, .notNeeded, "speakers without a mic don't measure yet")
        m.micAnswer = .micWithCalibration
        XCTAssertEqual(item(m, .microphone).state, .problem)
        XCTAssertEqual(item(m, .microphone).action, .openMicrophoneSettings)
        perms.set(mic: .notDetermined); m.refresh()
        XCTAssertEqual(item(m, .microphone).state, .warning)
        XCTAssertNil(item(m, .microphone).action)
        perms.set(mic: .granted); m.refresh()
        XCTAssertEqual(item(m, .microphone).state, .ok)
    }

    func testSampleRateMatch() async throws {
        let h = try Harness(devices: [Devices.speakers, Devices.otherRateMic, Devices.virtualLoop]); defer { h.cleanup() }
        let app = await makeApp(h, permissions: RecordingPermissions())
        let m = app.makeSetupAssistant(conditions: FakeConditions())
        m.subject = .speakers
        m.micAnswer = .micWithoutCalibration
        m.inputUID = Devices.speakers.uid
        XCTAssertEqual(item(m, .sampleRate).state, .ok, "same device")
        m.inputUID = Devices.virtualLoop.uid
        XCTAssertEqual(item(m, .sampleRate).state, .ok, "both 48 kHz")
        m.inputUID = Devices.otherRateMic.uid
        let i = item(m, .sampleRate)
        XCTAssertEqual(i.state, .warning)
        XCTAssertTrue(i.detail.contains("48 kHz") && i.detail.contains("44.1 kHz"), i.detail)
        XCTAssertNotNil(i.fix)
    }

    func testOutputWarnings() async throws {
        let aggregate = DeviceSummary(uid: "agg", name: "Multi-Output Device", transport: "aggregate", outputChannels: 2,
                                      sampleRate: 48_000, isDefaultOutput: true)
        let h = try Harness(devices: [aggregate, Devices.builtInSpeakers]); defer { h.cleanup() }
        let app = await makeApp(h, permissions: RecordingPermissions())
        let m = app.makeSetupAssistant(conditions: FakeConditions())
        var i = item(m, .output)
        XCTAssertEqual(i.state, .warning)
        XCTAssertTrue(i.detail.contains("multi-output"), i.detail)
        XCTAssertEqual(i.action, .openSoundSettings)

        // Physical default, but the user picked another output.
        h.devices.set([Devices.speakers, Devices.builtInSpeakers])
        m.refresh()
        XCTAssertEqual(item(m, .output).state, .ok)
        m.outputUID = Devices.builtInSpeakers.uid
        i = item(m, .output)
        XCTAssertEqual(i.state, .warning)
        XCTAssertTrue(i.detail.contains("follows the default output"), i.detail)

        // Hog mode on the default output.
        let hog = app.makeSetupAssistant(conditions: FakeConditions(hogged: [Devices.speakers.uid: HogModeOwner(pid: 99, appName: "Some DAW")]))
        i = item(hog, .output)
        XCTAssertEqual(i.state, .problem)
        XCTAssertTrue(i.detail.contains("Some DAW") && i.detail.contains("hog"), i.detail)
        XCTAssertNotNil(i.fix)

        // MonitorPower's own virtual output as the default.
        h.devices.set([DeviceSummary(uid: MonitorPowerVirtualDevice.outputUID, name: "MonitorPower Output", transport: "virtual",
                                     isVirtual: true, outputChannels: 2, isDefaultOutput: true)])
        m.refresh()
        XCTAssertEqual(item(m, .output).state, .problem)
        XCTAssertEqual(item(m, .output).action, .openSoundSettings)

        // No output at all.
        h.devices.set([])
        m.refresh()
        XCTAssertEqual(item(m, .output).state, .problem)
        XCTAssertNil(m.outputUID)
    }

    func testMicCalibrationState() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await makeApp(h, permissions: RecordingPermissions())
        let m = app.makeSetupAssistant(conditions: FakeConditions())
        m.subject = .speakers
        m.micAnswer = .micWithCalibration
        m.inputUID = Devices.speakers.uid
        var i = item(m, .micCalibration)
        XCTAssertEqual(i.state, .warning)
        XCTAssertTrue(i.fix?.contains("Measure window") == true)
        m.micAnswer = .micWithoutCalibration
        XCTAssertTrue(item(m, .micCalibration).detail.contains("No file"))
        let e = try importCal(app, root: h.root, for: Devices.speakers.uid)
        m.refresh()
        i = item(m, .micCalibration)
        XCTAssertEqual(i.state, .ok)
        XCTAssertTrue(i.detail.contains(e.displayName), i.detail)
    }

    func testAllReadyWhenEverythingIsFine() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await makeApp(h, permissions: RecordingPermissions(mic: .granted, system: .granted))
        _ = try importCal(app, root: h.root, for: Devices.speakers.uid)
        let m = app.makeSetupAssistant(conditions: FakeConditions())
        m.subject = .speakers
        m.micAnswer = .micWithCalibration
        m.inputUID = Devices.speakers.uid
        XCTAssertTrue(m.allReady, "\(m.readiness.filter { $0.state != .ok })")
    }

    func testChecklistFollowsDeviceChangesLive() async throws {
        let h = try Harness(devices: [Devices.speakers, Devices.otherRateMic]); defer { h.cleanup() }
        let app = await makeApp(h, permissions: RecordingPermissions())
        let m = app.makeSetupAssistant(conditions: FakeConditions())
        m.subject = .speakers
        m.micAnswer = .micWithoutCalibration
        m.inputUID = Devices.otherRateMic.uid
        XCTAssertEqual(item(m, .sampleRate).state, .warning)
        let observer = Task { await m.observeChanges() }
        defer { observer.cancel() }
        try? await Task.sleep(nanoseconds: 50_000_000)
        var fixed = Devices.otherRateMic
        fixed.sampleRate = 48_000
        h.devices.set([Devices.speakers, fixed])
        await waitUntil { self.item(m, .sampleRate).state == .ok }
    }

    func testSettingsButtonsOnlyOpenSystemSettings() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await makeApp(h, permissions: RecordingPermissions(mic: .denied, system: .denied))
        let m = app.makeSetupAssistant(conditions: FakeConditions())
        m.subject = .speakers
        m.micAnswer = .micWithCalibration
        for i in m.readiness { if let a = i.action { m.perform(a) } }
        XCTAssertEqual(h.urls.opened.count, 2)
        XCTAssertTrue(h.urls.opened.allSatisfy { $0.scheme == "x-apple.systempreferences" }, "\(h.urls.opened)")
        XCTAssertTrue(h.urls.opened.contains { $0.absoluteString.contains("Privacy_AudioCapture") })
        XCTAssertTrue(h.urls.opened.contains { $0.absoluteString.contains("Privacy_Microphone") })
    }

    // MARK: First run

    func testFirstRunFlag() async throws {
        let h = try Harness(); defer { h.cleanup() }
        do {
            let app = await makeApp(h, permissions: RecordingPermissions())
            XCTAssertTrue(app.setupAssistantShouldAutoShow)
            let m = app.makeSetupAssistant(conditions: FakeConditions())
            XCTAssertTrue(app.setupAssistantShouldAutoShow, "creating the model doesn't mark it seen")
            m.markShown()
            XCTAssertFalse(app.setupAssistantShouldAutoShow)
            app.shutdown()
        }
        // Persisted: a new launch on the same support directory doesn't show it again.
        let again = await makeApp(h, permissions: RecordingPermissions())
        XCTAssertFalse(again.setupAssistantShouldAutoShow)
        // It still opens from the menu (a fresh model starts at the first question).
        XCTAssertEqual(again.makeSetupAssistant(conditions: FakeConditions()).step, .subject)
    }

    func testSkipMarksSeenOnEveryStep() async throws {
        for step in M.Step.allCases {
            let h = try Harness(); defer { h.cleanup() }
            let app = await makeApp(h, permissions: RecordingPermissions())
            let m = app.makeSetupAssistant(conditions: FakeConditions())
            m.subject = .speakers; m.micAnswer = .noMic
            m.goTo(step)
            XCTAssertEqual(m.step, step)
            m.skip()
            XCTAssertTrue(m.isFinished)
            XCTAssertFalse(app.setupAssistantShouldAutoShow)
        }
    }

    func testSettingsFileWithoutTheFlagDecodesAsNotSeen() throws {
        let old = #"{"schemaVersion":1,"engineEnabled":true,"introAcknowledged":true}"#
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(old.utf8))
        XCTAssertFalse(s.setupAssistantSeen)
        XCTAssertTrue(M.shouldAutoShow(s))
        var seen = s
        seen.setupAssistantSeen = true
        let round = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(seen))
        XCTAssertTrue(round.setupAssistantSeen)
        XCTAssertFalse(M.shouldAutoShow(round))
    }

    // MARK: Silence

    func testNeverPromptsPlaysOrStartsTheEngine() async throws {
        let h = try Harness(devices: [Devices.speakers, Devices.otherRateMic, Devices.virtualLoop]); defer { h.cleanup() }
        let perms = RecordingPermissions(mic: .notDetermined, system: .notDetermined)
        let app = await makeApp(h, permissions: perms)
        let startsBefore = h.engine.startCount
        for subject in M.Subject.allCases {
            for mic in M.MicAnswer.allCases {
                let m = app.makeSetupAssistant(conditions: FakeConditions())
                m.markShown()
                m.subject = subject
                m.next()
                m.micAnswer = mic
                m.next()
                m.next()
                XCTAssertEqual(m.step, .summary)
                m.refresh()
                for i in m.readiness { if let a = i.action { m.perform(a) } }
                _ = m.allReady
                let observer = Task { await m.observeChanges() }
                h.devices.set(h.devices.devices())
                try? await Task.sleep(nanoseconds: 20_000_000)
                observer.cancel()
                m.performPrimaryAction()
            }
        }
        XCTAssertGreaterThan(perms.readCount, 0, "permission state was read")
        XCTAssertEqual(perms.requests, 0, "never asked for the microphone")
        XCTAssertEqual(h.audio.callCount, 0, "never played or recorded")
        XCTAssertEqual(h.engine.startCount, startsBefore, "never started the engine")
        XCTAssertEqual(startsBefore, 0)
        XCTAssertFalse(app.engineEnabled)
        XCTAssertTrue(h.urls.opened.allSatisfy { $0.scheme == "x-apple.systempreferences" })
    }
    // MARK: Previews

    func testSetupAssistantPreviewsRender() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MPSetupPreviews-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let out = ProcessInfo.processInfo.environment["MP_T33_PREVIEW_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? root.appendingPathComponent("png", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let (env, _) = AppEnvironment.preview(root: root)
        let app = AppModel(environment: env)
        app.settings.update { $0.setupAssistantSeen = true }
        await app.launch()
        var written: [String] = []
        var failures: [String] = []
        let problems = SetupAssistantPreviews.render(app: app) { name, view, size, dark in
            do { _ = try PreviewRenderer.render(view, size: size, dark: dark, to: out.appendingPathComponent(name + ".png")); written.append(name) }
            catch { failures.append("\(name): \(error)") }
        }
        app.shutdown()
        XCTAssertEqual(problems, [])
        XCTAssertEqual(failures, [])
        XCTAssertEqual(written, SetupAssistantPreviews.names)
        for n in written {
            let size = (try? FileManager.default.attributesOfItem(atPath: out.appendingPathComponent(n + ".png").path)[.size] as? Int) ?? 0
            XCTAssertGreaterThan(size, 10_000, n)
        }
    }
}

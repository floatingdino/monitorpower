import Foundation
import MPAudio
import MPHost
import MPProfile
import XCTest
@testable import MPAppKit

/// T66: the Microphones tab meters the selected device's channels as soon as it is visible (metering only, nothing
/// played), with the microphone permission state and a clear reason when there is nothing to meter.
/// T68: the menu's "Hear yourself" switch is a facade over the inputs' "My headphones" sends (post-FX): on creates /
/// re-enables a headphone send and starts the inputs through the headphone confirmation, off bypasses the headphone
/// sends while Other apps keep running. No audio I/O (fake hosts).
@MainActor
final class T66T68MicrophonesTests: XCTestCase {
    static let traits = [
        OutputDeviceTraits(uid: "usb-iface", name: "Test Interface", transport: .usb),
        OutputDeviceTraits(uid: Devices.builtInSpeakers.uid, name: Devices.builtInSpeakers.name, transport: .builtIn, dataSourceName: "Internal Speakers"),
        OutputDeviceTraits(uid: Devices.virtualLoop.uid, name: Devices.virtualLoop.name, transport: .virtual),
    ]

    private func harness(devices: [DeviceSummary]? = nil, driver: Bool = true, mic: PermissionState = .granted, grant: Bool = true,
                         safeMode: Bool = false) throws -> (Harness, InertInputFXHost, FakeMetering) {
        var h = try devices.map { try Harness(devices: $0, safeMode: safeMode) } ?? Harness(safeMode: safeMode)
        h.permissions = FakePermissions(mic: mic, grantOnRequest: grant)
        let fx = InertInputFXHost(outputTraits: Self.traits, simulateRunning: !safeMode)
        let metering = FakeMetering()
        h.host = HostServices(effects: InertEffectsHost(catalogue: Plugins.catalogue), sidetone: RefusingSidetoneProvider(),
                              processedMic: InertProcessedMicHost(driverInstalled: driver), defaultInput: FakeDefaultInput("usb-iface", log: EventLog()),
                              inputMetering: metering, inputFX: fx)
        return (h, fx, metering)
    }

    // MARK: T66

    func testLevelsShowAsSoonAsTheTabIsVisibleAndStopWhenHidden() async throws {
        let (h, fx, metering) = try harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let m = app.inputFX
        XCTAssertEqual(m.levelState, .idle)
        XCTAssertTrue(metering.requests.isEmpty, "nothing is opened before the tab is visible")
        m.beginLevelMetering()
        await waitUntil { m.levelState == .running }
        XCTAssertEqual(metering.requests.first?.0, "usb-iface")
        XCTAssertEqual(metering.requests.first?.1, [0, 1], "every channel of the default input, without adding anything")
        await waitUntil { !m.channelLevels.isEmpty }
        XCTAssertTrue(m.strips.isEmpty)
        XCTAssertTrue(fx.applied.isEmpty, "metering only: the input engine (and any output) is not started")
        // Another device while visible: the overview follows it.
        m.selectDevice(Devices.virtualLoop.uid)
        await waitUntil { m.levelState == .running && metering.requests.count == 2 }
        XCTAssertEqual(metering.requests.last?.1, Array(0..<8))
        XCTAssertFalse(metering.meters[0].running, "the previous device's meter stopped")
        // Hidden: stops.
        m.endLevelMetering()
        XCTAssertEqual(m.levelState, .idle)
        XCTAssertTrue(m.channelLevels.isEmpty)
        XCTAssertFalse(metering.meters[1].running)
    }

    func testPermissionIsShownAndOnlyAskedOnClick() async throws {
        let (h, _, metering) = try harness(mic: .notDetermined); defer { h.cleanup() }
        let app = await h.makeApp()
        let m = app.inputFX
        m.beginLevelMetering()
        XCTAssertEqual(m.levelState, .needsPermission)
        XCTAssertTrue(metering.requests.isEmpty, "no capture (and so no system prompt) before the click")
        m.requestMicrophoneAccess()
        await waitUntil { m.levelState == .running }
        XCTAssertEqual(metering.requests.count, 1)
        m.endLevelMetering()

        let (h2, _, metering2) = try harness(mic: .denied); defer { h2.cleanup() }
        let app2 = await h2.makeApp()
        app2.inputFX.beginLevelMetering()
        XCTAssertEqual(app2.inputFX.levelState, .denied)
        XCTAssertTrue(metering2.requests.isEmpty)
    }

    func testNoInputDeviceAndSafeModeSayWhy() async throws {
        let (h, _, metering) = try harness(devices: [Devices.builtInSpeakers]); defer { h.cleanup() }
        let app = await h.makeApp()
        app.inputFX.beginLevelMetering()
        XCTAssertEqual(app.inputFX.levelState, .noDevice)
        XCTAssertTrue(metering.requests.isEmpty)

        let (h2, _, metering2) = try harness(safeMode: true); defer { h2.cleanup() }
        let app2 = await h2.makeApp()
        app2.inputFX.beginLevelMetering()
        guard case .unavailable = app2.inputFX.levelState else { return XCTFail("\(app2.inputFX.levelState)") }
        XCTAssertTrue(metering2.requests.isEmpty)
    }

    func testStripInMetersFallBackToTheOverview() async throws {
        let (h, _, _) = try harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let m = app.inputFX
        m.applyPreset(.allMono)
        XCTAssertNil(m.inputMeters(m.strips[0].id), "engine meters only while running")
        m.beginLevelMetering()
        await waitUntil { m.overviewInputMeters(m.strips[0].id) != nil }
        XCTAssertEqual(m.stripName(forChannel: 0), m.strips[0].name)
        m.endLevelMetering()
    }

    // MARK: T68

    func testHearYourselfCreatesAHeadphoneSendConfirmsOnceAndBypasses() async throws {
        let (h, fx, _) = try harness(driver: false); defer { h.cleanup() }
        let app = await h.makeApp()
        app.settings.update { $0.sidetone.gainDB = -14 }
        let st = app.sidetone, m = app.inputFX
        XCTAssertFalse(st.isOn, "nothing starts at launch")
        XCTAssertTrue(fx.applied.isEmpty)

        st.setEnabled(true)
        XCTAssertEqual(m.strips.count, 1, "an input is created for input 1")
        let s = try XCTUnwrap(m.strips.first)
        XCTAssertEqual(s.layout, .mono(channel: 0))
        XCTAssertEqual(s.routes.map(\.destination), [.monitor(deviceUID: "usb-iface", channels: [0, 1])])
        XCTAssertEqual(s.routes.first?.levelDB, -14, "the old sidetone level")
        XCTAssertNotNil(st.confirmation, "a physical output is confirmed as headphones first")
        XCTAssertTrue(st.isOn, "the switch shows the pending request")
        XCTAssertTrue(fx.applied.isEmpty)
        st.confirmHeadphones()
        await m.settled()
        XCTAssertTrue(m.isRunning)
        XCTAssertTrue(st.isOn)
        XCTAssertTrue(m.sends(s.id, to: .headphones), "the tab's tick and the menu switch agree")
        XCTAssertEqual(fx.applied.last?.strips.first?.routes.count, 1)

        // Off: the headphone send is bypassed; with nothing else to play to, the device stops.
        st.setEnabled(false)
        await m.settled()
        XCTAssertFalse(st.isOn)
        XCTAssertFalse(m.sends(s.id, to: .headphones))
        XCTAssertFalse(m.isRunning)
        XCTAssertEqual(m.headphoneRoutes(s.id).count, 1, "the send's device/level are kept")

        // On again: the same send, already confirmed → runs straight away.
        let routeID = m.headphoneRoutes(s.id).first?.id
        st.setEnabled(true)
        XCTAssertNil(st.confirmation)
        await m.settled()
        XCTAssertTrue(m.isRunning)
        XCTAssertTrue(st.isOn)
        XCTAssertEqual(m.headphoneRoutes(s.id).map(\.id), [routeID].compactMap { $0 })
        XCTAssertEqual(m.strips.count, 1)
    }

    func testOffKeepsOtherAppsRunning() async throws {
        let (h, fx, _) = try harness(driver: true); defer { h.cleanup() }
        let app = await h.makeApp()
        let st = app.sidetone, m = app.inputFX
        m.applyPreset(.allMono)
        let id = m.strips[0].id
        XCTAssertTrue(m.sends(id, to: .otherApps))
        m.setSends(id, to: .headphones, true)
        m.start()
        m.confirmHeadphones()
        await m.settled()
        XCTAssertTrue(st.isOn, "a tab tick to My headphones shows in the menu")

        st.setEnabled(false)
        await m.settled()
        XCTAssertTrue(m.isRunning, "Other apps keeps running")
        XCTAssertFalse(st.isOn)
        let applied = try XCTUnwrap(fx.applied.last)
        XCTAssertTrue(applied.strips.allSatisfy { $0.routes.allSatisfy { !$0.enabled || $0.destination == .processedMic } })
        XCTAssertTrue(m.isProcessedMicRunning)

        st.setEnabled(true)
        await m.settled()
        XCTAssertTrue(st.isOn)
        XCTAssertEqual(fx.applied.last?.strips.first(where: { $0.id == id })?.routes.filter { $0.enabled }.count, 2)
        XCTAssertEqual(m.strips.filter { m.sends($0.id, to: .headphones) }.map(\.id), [id], "only the send it turned off comes back")
    }

    func testCancelOnTheHeadphoneQuestionTurnsTheSwitchBackOff() async throws {
        let (h, fx, _) = try harness(driver: false); defer { h.cleanup() }
        let app = await h.makeApp()
        let st = app.sidetone
        st.setEnabled(true)
        XCTAssertNotNil(st.confirmation)
        st.cancelConfirmation()
        await app.inputFX.settled()
        XCTAssertFalse(st.isOn)
        XCTAssertNil(st.confirmation)
        XCTAssertTrue(app.inputFX.strips.allSatisfy { !app.inputFX.sends($0.id, to: .headphones) })
        XCTAssertTrue(fx.applied.isEmpty)
    }

    func testOldSidetoneSettingsMigrateIntoTheFirstHeadphoneSend() async throws {
        let (h, fx, _) = try harness(driver: false); defer { h.cleanup() }
        let app = await h.makeApp()
        app.settings.update {
            $0.sidetone = Sidetone.Settings(inputDeviceUID: "usb-iface", inputChannel: 1, output: .device(uid: Devices.virtualLoop.uid),
                                            outputChannels: [2, 3], gainDB: -9, highPassHz: 150)
        }
        app.sidetone.setEnabled(true)
        let s = try XCTUnwrap(app.inputFX.strips.first)
        XCTAssertEqual(s.layout, .mono(channel: 1), "the sidetone's input channel")
        XCTAssertEqual(s.routes.first?.destination, .monitor(deviceUID: Devices.virtualLoop.uid, channels: [2, 3]))
        XCTAssertEqual(s.routes.first?.levelDB, -9)
        XCTAssertNil(app.sidetone.confirmation, "a virtual output needs no headphone confirmation")
        await app.inputFX.settled()
        XCTAssertTrue(app.sidetone.isOn)
        XCTAssertEqual(fx.applied.count, 1)
    }

    func testSpeakersAreNeverUsed() async throws {
        let (h, fx, _) = try harness(devices: [Devices.otherRateMic, Devices.builtInSpeakers]); defer { h.cleanup() }
        let app = await h.makeApp()
        app.sidetone.setEnabled(true)
        await app.inputFX.settled()
        XCTAssertFalse(app.sidetone.isOn)
        XCTAssertNotNil(app.sidetone.error)
        XCTAssertNil(app.sidetone.confirmation)
        XCTAssertTrue(fx.applied.isEmpty)
    }

    func testSafeModeRefuses() async throws {
        let (h, fx, _) = try harness(safeMode: true); defer { h.cleanup() }
        let app = await h.makeApp()
        app.sidetone.setEnabled(true)
        XCTAssertFalse(app.sidetone.isOn)
        XCTAssertNotNil(app.sidetone.error)
        XCTAssertTrue(fx.applied.isEmpty)
    }
}

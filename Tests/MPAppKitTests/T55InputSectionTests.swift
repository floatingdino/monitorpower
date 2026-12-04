import Foundation
import MPAudio
import MPHost
import MPProfile
import XCTest
@testable import MPAppKit

/// T55: the merged input section — destinations in plain words, microphone permission, visible status per
/// destination, "no signal" hint, and the one-time migration of the old processed-microphone settings.
@MainActor
final class T55InputSectionTests: XCTestCase {
    static let traits = [
        OutputDeviceTraits(uid: "usb-iface", name: "Test Interface", transport: .usb),
        OutputDeviceTraits(uid: Devices.builtInSpeakers.uid, name: Devices.builtInSpeakers.name, transport: .builtIn, dataSourceName: "Internal Speakers"),
        OutputDeviceTraits(uid: Devices.virtualLoop.uid, name: Devices.virtualLoop.name, transport: .virtual),
    ]

    private func harness(driver: Bool = true, mic: PermissionState = .granted, grant: Bool = true) throws -> (Harness, InertInputFXHost) {
        var h = try Harness()
        h.permissions = FakePermissions(mic: mic, grantOnRequest: grant)
        let fx = InertInputFXHost(outputTraits: Self.traits, simulateRunning: true)
        h.host = HostServices(effects: InertEffectsHost(catalogue: Plugins.catalogue), sidetone: RefusingSidetoneProvider(),
                              processedMic: InertProcessedMicHost(driverInstalled: driver), defaultInput: FakeDefaultInput("usb-iface", log: EventLog()),
                              inputMetering: RefusingInputMetering(), inputFX: fx)
        return (h, fx)
    }

    func testDestinationsInPlainWords() async throws {
        let (h, fx) = try harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let m = app.inputFX
        XCTAssertEqual(m.deviceUID, "usb-iface")
        m.applyPreset(.allMono)
        let id = m.strips[0].id
        XCTAssertTrue(m.sends(id, to: .otherApps), "with the driver new inputs go to other apps")
        XCTAssertFalse(m.sends(id, to: .headphones))
        // My headphones: never the speakers; the input device itself when it has outputs.
        m.setSends(id, to: .headphones, true)
        XCTAssertEqual(m.headphoneRoutes(id).map(\.destination), [.monitor(deviceUID: "usb-iface", channels: [0, 1])])
        m.setSends(id, to: .headphones, false)
        XCTAssertFalse(m.sends(id, to: .headphones))
        XCTAssertEqual(m.headphoneRoutes(id).count, 1, "turning off keeps the device/level choice")
        m.setSends(id, to: .headphones, true)
        XCTAssertEqual(m.headphoneRoutes(id).count, 1, "turning on again re-enables it")
        // A confirmed output is preferred for new inputs' headphones.
        app.settings.update { $0.sidetoneConfirmations = [.init(uid: Devices.virtualLoop.uid, dataSourceName: nil)] }
        let second = m.strips[1].id
        m.setSends(second, to: .headphones, true)
        XCTAssertEqual(m.headphoneRoutes(second).first?.destination.deviceUID, Devices.virtualLoop.uid)
        // The interface needs the headphone confirmation; starting asks, nothing is handed over first.
        m.start()
        XCTAssertNotNil(m.confirmation)
        XCTAssertTrue(fx.applied.isEmpty)
        m.confirmHeadphones()
        await m.settled()
        XCTAssertTrue(m.isRunning)
        XCTAssertEqual(m.status.level, .running)
        XCTAssertTrue(m.status.title.hasPrefix("On — playing to"), m.status.title)
        XCTAssertTrue(m.status.title.contains("Other apps"), m.status.title)
        XCTAssertTrue(m.isProcessedMicRunning)
    }

    func testWithoutTheDriverNewInputsHaveNoRouteAndStartExplains() async throws {
        let (h, _) = try harness(driver: false); defer { h.cleanup() }
        let app = await h.makeApp()
        let m = app.inputFX
        m.addStrip(stereo: false)
        XCTAssertEqual(m.strips[0].routes, [])
        m.start()
        XCTAssertEqual(m.error?.message, "Choose My headphones for at least one input.")
    }

    /// Regression: inputs used to start without the microphone permission and run silently.
    func testMicrophonePermissionIsCheckedBeforeStarting() async throws {
        let (h, fx) = try harness(mic: .denied); defer { h.cleanup() }
        let app = await h.makeApp()
        let m = app.inputFX
        m.addStrip(stereo: false)
        m.start()
        await m.settled()
        XCTAssertEqual(m.error?.recovery, .openMicrophoneSettings)
        XCTAssertTrue(fx.applied.isEmpty, "nothing opened without the permission")
        XCTAssertFalse(m.isRunning)

        let (h2, fx2) = try harness(mic: .notDetermined, grant: true); defer { h2.cleanup() }
        let app2 = await h2.makeApp()
        app2.inputFX.addStrip(stereo: false)
        app2.inputFX.start()
        await app2.inputFX.settled()
        XCTAssertTrue(app2.inputFX.isRunning, "asked, granted, started")
        XCTAssertEqual(fx2.applied.count, 1)

        let (h3, fx3) = try harness(mic: .notDetermined, grant: false); defer { h3.cleanup() }
        let app3 = await h3.makeApp()
        app3.inputFX.addStrip(stereo: false)
        app3.inputFX.start()
        await app3.inputFX.settled()
        XCTAssertFalse(app3.inputFX.isRunning)
        XCTAssertEqual(app3.inputFX.error?.recovery, .openMicrophoneSettings)
        XCTAssertTrue(fx3.applied.isEmpty)
    }

    /// Regression: a destination that stopped after starting (device unplugged, failed restart, safety mute) still
    /// showed as running; now the status line says where and why.
    func testStatusShowsEachDestinationsState() async throws {
        let (h, fx) = try harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let m = app.inputFX
        m.addStrip(stereo: false)
        m.start()
        await m.settled()
        XCTAssertEqual(m.status.level, .running)
        fx.stateOverrides = [MonitorPowerVirtualDevice.micFeedUID: .failed("MonitorPower Mic could not switch to 96 kHz")]
        XCTAssertEqual(m.status.level, .problem)
        XCTAssertEqual(m.status.details, ["Other apps stopped: MonitorPower Mic could not switch to 96 kHz"])
        fx.stateOverrides = [MonitorPowerVirtualDevice.micFeedUID: .waitingForDevice(uid: "usb-iface")]
        XCTAssertEqual(m.status.details, ["Other apps: waiting for Test Interface to come back."])
        m.stop()
        XCTAssertEqual(m.status.level, .off)
    }

    func testNoSignalHint() async throws {
        let (h, fx) = try harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let m = app.inputFX
        var clock = Date(timeIntervalSince1970: 1_000)
        m.now = { clock }
        m.addStrip(stereo: false)
        let id = m.strips[0].id
        m.start()
        await m.settled()
        fx.inputLevelDB = -140
        _ = m.inputMeters(id)
        XCTAssertNil(m.noSignalHint(id), "not before 3 s")
        clock += 4
        _ = m.inputMeters(id)
        XCTAssertEqual(m.noSignalHint(id), "No signal on In 1. Check the cable, the input's gain knob, and that it's the right input.")
        fx.inputLevelDB = -30
        _ = m.inputMeters(id)
        XCTAssertNil(m.noSignalHint(id))
    }

    /// The old processed-microphone settings become an input sending to other apps, once, with their plug-ins.
    func testLegacyProcessedMicIsMigratedIntoAnInput() async throws {
        let (h, _) = try harness(); defer { h.cleanup() }
        let eq = PluginChainState.Slot(id: UUID(), plugin: PluginIdentifier.Apple.nBandEQ.stringValue, name: "AUNBandEQ", manufacturer: "Apple",
                                       version: nil, bypassed: false, mix: 1, stateEncoding: "plist-binary-base64", state: "AAAA")
        let settings = SettingsStore(url: h.paths.settingsFile)
        settings.update {
            $0.processedMic.inputUID = "usb-iface"; $0.processedMic.inputChannels = [1]; $0.processedMic.enabled = true
            $0.processedMic.chain = PluginChainState(role: PluginChainState.Role.input, channelCount: 1, slots: [eq])
        }
        let app = await h.makeApp()
        let m = app.inputFX
        XCTAssertEqual(m.deviceUID, "usb-iface")
        let s = try XCTUnwrap(m.strips.first)
        XCTAssertEqual(m.strips.count, 1)
        XCTAssertEqual(s.name, "Microphone")
        XCTAssertEqual(s.layout, .mono(channel: 1))
        XCTAssertEqual(s.routes.map(\.destination), [.processedMic])
        XCTAssertEqual(s.chain?.slots, [eq], "plug-ins and their saved settings carried over")
        XCTAssertEqual(s.chain?.role, s.chainRole)
        XCTAssertFalse(m.isRunning, "migration never starts anything")
        XCTAssertNotNil(m.notice)
        XCTAssertNil(app.settings.settings.processedMic.inputUID, "runs once")
        XCTAssertEqual(app.settings.settings.processedMic.chain?.slots, [eq], "old chain kept as a backup")
        // Persisted in input-strips.json; a second model does not migrate again.
        let again = InputFXModel(app: app)
        XCTAssertEqual(again.document, m.document)

        // A channel already used by an input: the route is added to it; its own plug-ins win (and the user is told).
        let (h2, _) = try harness(); defer { h2.cleanup() }
        let store = InputStripStore(url: h2.paths.inputStripsFile)
        let mine = PluginChainState.Slot(id: UUID(), plugin: PluginIdentifier.Apple.peakLimiter.stringValue, name: "AUPeakLimiter",
                                         manufacturer: "Apple", version: nil, bypassed: false, mix: 1, stateEncoding: nil, state: nil)
        let existing = InputStrip(name: "Vox", layout: .stereo(left: 0, right: 1), routes: [InputStripRoute(destination: .monitor(deviceUID: "usb-iface", channels: [0, 1]))])
        var withChain = existing
        withChain.chain = PluginChainState(role: existing.chainRole, channelCount: 2, slots: [mine])
        try store.save(InputStripsDocument(devices: [InputDeviceStrips(deviceUID: "usb-iface", deviceName: "Test Interface", channelCount: 2, strips: [withChain])]))
        let st2 = SettingsStore(url: h2.paths.settingsFile)
        st2.update { $0.processedMic.inputUID = "usb-iface"; $0.processedMic.chain = PluginChainState(role: "input", channelCount: 1, slots: [eq]) }
        let app2 = await h2.makeApp()
        let v = try XCTUnwrap(app2.inputFX.strips.first)
        XCTAssertEqual(app2.inputFX.strips.count, 1)
        XCTAssertEqual(v.routes.map(\.destination.kind), [.monitor, .processedMic])
        XCTAssertEqual(v.chain?.slots.map(\.name), ["AUPeakLimiter"])
        XCTAssertTrue(app2.inputFX.notice?.contains("AUNBandEQ") ?? false)
    }
}

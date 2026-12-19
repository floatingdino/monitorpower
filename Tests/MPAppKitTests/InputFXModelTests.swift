import Foundation
import MPAudio
import MPHost
import MPProfile
import XCTest
@testable import MPAppKit

/// Input effects view model (T27): grouping presets, persistence in its own file, the headphone confirmation before
/// any physical output, refusal of speakers, live edits reaching the host, safe mode. No audio I/O (fake host).
@MainActor
final class InputFXModelTests: XCTestCase {
    static let eightIn = DeviceSummary(uid: "iface8", name: "Eight Input Interface", transport: "usb",
                                       inputChannels: 8, outputChannels: 4, sampleRate: 48_000, isDefaultInput: true)
    static let traits = [
        OutputDeviceTraits(uid: "iface8", name: "Eight Input Interface", transport: .usb),
        OutputDeviceTraits(uid: Devices.builtInSpeakers.uid, name: Devices.builtInSpeakers.name, transport: .builtIn, dataSourceName: "Internal Speakers"),
        OutputDeviceTraits(uid: Devices.virtualLoop.uid, name: Devices.virtualLoop.name, transport: .virtual),
    ]

    private func harness(safeMode: Bool = false) throws -> (Harness, InertInputFXHost) {
        var h = try Harness(devices: [Self.eightIn, Devices.builtInSpeakers, Devices.virtualLoop], safeMode: safeMode)
        let host = InertInputFXHost(outputTraits: Self.traits, simulateRunning: !safeMode)
        h.host = HostServices(effects: InertEffectsHost(), sidetone: RefusingSidetoneProvider(), processedMic: InertProcessedMicHost(),
                              defaultInput: RefusingDefaultInputSwitcher(), inputMetering: RefusingInputMetering(), inputFX: host)
        return (h, host)
    }

    func testPresetsPersistInTheirOwnFile() async throws {
        let (h, _) = try harness()
        defer { h.cleanup() }
        let app = await h.makeApp()
        let m = app.inputFX
        XCTAssertEqual(m.deviceUID, "iface8", "default input with channels")
        XCTAssertEqual(m.channelCount, 8)
        m.applyPreset(.stereoPairs)
        XCTAssertEqual(m.strips.map(\.layout.displayName), ["In 1–2", "In 3–4", "In 5–6", "In 7–8"])
        m.applyPreset(.allMono)
        XCTAssertEqual(m.strips.count, 8)
        XCTAssertEqual(m.groupingProblems, [])
        let vocal = m.strips[2].id
        m.rename(vocal, "Vocal")
        m.addRoute(.monitor, to: vocal)
        XCTAssertEqual(m.strips[2].routes.first?.destination, .monitor(deviceUID: "iface8", channels: [0, 1]))
        // Its own file, next to (not inside) the profile store.
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.paths.inputStripsFile.path))
        XCTAssertEqual(h.paths.inputStripsFile.lastPathComponent, "input-strips.json")
        XCTAssertTrue(app.profiles.allSatisfy { $0.pluginChain.allSatisfy { !$0.key.contains("input.strip") } })
        let reloaded = InputFXModel(app: app)
        XCTAssertEqual(reloaded.document, m.document)
        XCTAssertEqual(reloaded.strips[2].name, "Vocal")
        // A level/pan saved before those controls went is reset to 0 dB, centre on load (and saved).
        var doc = m.document
        doc.devices[0].strips[2].gainDB = 9
        doc.devices[0].strips[2].pan = -0.4
        try InputStripStore(url: h.paths.inputStripsFile).save(doc)
        let reset = InputFXModel(app: app)
        XCTAssertEqual(reset.strips[2].gainDB, 0)
        XCTAssertEqual(reset.strips[2].pan, 0)
        XCTAssertEqual(try InputStripStore(url: h.paths.inputStripsFile).load(), reset.document)
        // Regroup to pairs keeps nothing that no longer fits but copies the routes.
        m.applyPreset(.stereoPairs)
        XCTAssertEqual(m.strips.count, 4)
        XCTAssertTrue(m.strips.allSatisfy { !$0.routes.isEmpty })
        // Add/remove strips within the free inputs.
        m.removeStrip(m.strips[3].id)
        XCTAssertEqual(m.unusedChannels, [6, 7])
        m.addStrip(stereo: false)
        XCTAssertEqual(m.strips.last?.layout, .mono(channel: 6))
        XCTAssertEqual(m.layoutChoices(for: m.strips.last!.id), [.mono(channel: 6), .mono(channel: 7), .stereo(left: 6, right: 7)])
        m.addStrip(stereo: true)
        XCTAssertNotNil(m.error, "no two free inputs left")
    }

    func testPhysicalOutputNeedsConfirmationAndLiveEditsReachTheHost() async throws {
        let (h, host) = try harness()
        defer { h.cleanup() }
        let app = await h.makeApp()
        let m = app.inputFX
        m.applyPreset(.stereoPairs)
        let keys = m.strips[0].id
        m.addRoute(.monitor, to: keys)
        m.loadCatalogue()
        m.addEffect(PluginDescriptor(identifier: .Apple.nBandEQ, name: "AUNBandEQ", manufacturerName: "Apple", version: 1, componentFlags: 0,
                                     isV3: false, isSandboxSafe: true, canLoadInProcess: true, canLoadOutOfProcess: true,
                                     hasCustomView: false, tags: [], typeName: "Effect"), to: keys)
        XCTAssertEqual(m.effectRows(keys).map(\.name), ["AUNBandEQ"])
        XCTAssertEqual(m.strips[0].chain?.channelCount, 2)

        m.start()
        XCTAssertNotNil(m.confirmation, "a physical interface output is never used before the user confirms headphones")
        await m.settled()
        XCTAssertTrue(host.applied.isEmpty)
        XCTAssertFalse(m.isRunning)
        m.confirmHeadphones()
        await m.settled()
        XCTAssertTrue(m.isRunning)
        XCTAssertEqual(host.applied.last?.strips[0].routes.count, 1)
        XCTAssertTrue(app.settings.settings.sidetoneConfirmations.contains(.init(uid: "iface8", dataSourceName: nil)),
                      "confirmation shared with the sidetone")

        // Live edit → handed over.
        m.setMuted(keys, true)
        m.setFXBypassed(keys, true)
        await m.settled()
        XCTAssertEqual(host.applied.last?.strips[0].muted, true)
        XCTAssertEqual(host.applied.last?.strips[0].fxBypassed, true)

        // Built-in speakers: refused, the route is not handed over, others keep running.
        let mid = m.strips[1].id
        m.addRoute(.sidetone, to: mid)
        let r = m.strips[1].routes.last!.id
        m.setRouteDevice(r, in: mid, Devices.builtInSpeakers.uid)
        await m.settled()
        XCTAssertEqual(host.applied.last?.strips[1].routes.filter { $0.id == r }, [])
        XCTAssertTrue(m.issues.contains { $0.contains("Not played") })
        // A virtual output needs no confirmation.
        m.setRouteDevice(r, in: mid, Devices.virtualLoop.uid)
        await m.settled()
        XCTAssertEqual(host.applied.last?.strips[1].routes.map(\.id), [r])

        // An invalid grouping is not handed over; the last valid setup keeps running.
        let count = host.applied.count
        m.setLayout(mid, .mono(channel: 0))     // collides with the keys strip
        await m.settled()
        XCTAssertFalse(m.groupingProblems.isEmpty)
        XCTAssertEqual(host.applied.count, count)
        XCTAssertTrue(m.isRunning)
        m.setLayout(mid, .stereo(left: 2, right: 3))
        await m.settled()
        XCTAssertEqual(host.applied.count, count + 1)

        m.stop()
        XCTAssertFalse(m.isRunning)
        XCTAssertFalse(host.isRunning(deviceUID: "iface8"))
        XCTAssertEqual(m.config?.enabled, false)
    }

    func testStartNeedsRoutesAndSafeModeRefuses() async throws {
        let (h, host) = try harness()
        defer { h.cleanup() }
        let app = await h.makeApp()
        let m = app.inputFX
        m.start()
        XCTAssertNotNil(m.error, "no strips")
        m.applyPreset(.allMono)
        m.error = nil
        m.start()
        XCTAssertNotNil(m.error, "no routes")
        XCTAssertTrue(host.applied.isEmpty)
        // Quit stops everything.
        m.addRoute(.monitor, to: m.strips[0].id)
        m.setRouteDevice(m.strips[0].routes[0].id, in: m.strips[0].id, Devices.virtualLoop.uid)
        m.start()
        await m.settled()
        XCTAssertTrue(m.isRunning)
        app.shutdown()
        XCTAssertFalse(host.isRunning(deviceUID: "iface8"))

        let (hs, safeHost) = try harness(safeMode: true)
        defer { hs.cleanup() }
        let safe = await hs.makeApp()
        safe.inputFX.applyPreset(.allMono)
        safe.inputFX.addRoute(.monitor, to: safe.inputFX.strips[0].id)
        safe.inputFX.start()
        XCTAssertNotNil(safe.inputFX.error)
        await safe.inputFX.settled()
        XCTAssertTrue(safeHost.applied.isEmpty, "safe mode never reaches the host")
        XCTAssertTrue(HostServices.inert().inputFX is InertInputFXHost)
    }

    /// The offscreen previews include the input-strips section with three running strips (`MP_T27_PREVIEW_DIR` keeps them).
    func testPreviewRendersInputStrips() async throws {
        let keep = ProcessInfo.processInfo.environment["MP_T27_PREVIEW_DIR"]
        let dir = keep.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("MPPreviews-T27-\(UUID().uuidString)", isDirectory: true)
        defer { if keep == nil { try? FileManager.default.removeItem(at: dir) } }
        let out = await SharedPreviews.renderAll(to: dir)
        XCTAssertTrue(out.problems.isEmpty, "\(out.problems)")
        let png = try XCTUnwrap(out.files.first { $0.lastPathComponent == "more-monitoring-inputs.png" })
        XCTAssertGreaterThan((try FileManager.default.attributesOfItem(atPath: png.path)[.size] as? Int) ?? 0, 10_000)
    }
}

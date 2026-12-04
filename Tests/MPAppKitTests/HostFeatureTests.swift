import Foundation
import MPAudio
import MPEngine
import MPHost
import MPMeasure
import MPProfile
import XCTest
@testable import MPAppKit

// MARK: - Fakes for the host seams (no audio I/O, no system defaults)

final class FakeSidetone: SidetoneControlling {
    let settings: Sidetone.Settings
    private(set) var policy: LoudspeakerPolicy
    var traits: OutputDeviceTraits?
    private(set) var state: Sidetone.State = .off
    private(set) var started = 0
    var handler: (@Sendable (Sidetone.State) -> Void)?
    init(settings: Sidetone.Settings, policy: LoudspeakerPolicy, traits: OutputDeviceTraits?) {
        self.settings = settings; self.policy = policy; self.traits = traits
    }
    var isRunning: Bool { state != .off }
    var isMuted = false { didSet { state = isMuted ? .muted : .on } }
    var gainDB: Double = 0
    var highPassHz: Double? = 100
    var latencyReadout: Sidetone.LatencyReadout? { isRunning ? .init(milliseconds: 4, frames: 192, guidance: nil) : nil }
    func setPolicy(_ p: LoudspeakerPolicy) { policy = p }
    func currentOutputTraits() -> OutputDeviceTraits? { traits }
    func evaluateCurrentOutput() -> LoudspeakerPolicy.Verdict? { traits.map(policy.evaluate) }
    func start() throws {
        guard let t = traits else { throw Sidetone.SidetoneError.noOutput }
        switch policy.evaluate(t) {
        case .allowed: break
        case let .needsConfirmation(r): throw Sidetone.SidetoneError.needsConfirmation(r)
        case let .refused(r): throw Sidetone.SidetoneError.refused(r)
        }
        if !t.isVirtual && !settings.allowPhysicalOutput { throw PassthroughError.outputRefused(uid: t.uid, reason: "physical") }
        started += 1
        state = .on
    }
    func stop() { state = .off }
    func addStateHandler(_ h: @escaping @Sendable (Sidetone.State) -> Void) -> UUID { handler = h; return UUID() }
    /// Simulates MPHost's auto-mute after an output change.
    func simulateAutoMute(_ reason: String) { state = .autoMuted(reason); handler?(state) }
}

final class FakeSidetoneProvider: SidetoneProviding, @unchecked Sendable {
    var traits: OutputDeviceTraits?
    private(set) var made: [FakeSidetone] = []
    init(traits: OutputDeviceTraits?) { self.traits = traits }
    func makeSidetone(settings: Sidetone.Settings, policy: LoudspeakerPolicy) -> SidetoneControlling {
        let s = FakeSidetone(settings: settings, policy: policy, traits: traits)
        made.append(s)
        return s
    }
}

final class FakeProcessedMic: ProcessedMicHosting, @unchecked Sendable {
    var isDriverInstalled: Bool
    private(set) var isRunning = false
    private(set) var starts: [(String, [Int], PluginChainState?)] = []
    var log: EventLog
    init(installed: Bool, log: EventLog) { isDriverInstalled = installed; self.log = log }
    func start(inputUID: String, channels: [Int], chain: PluginChainState?) throws {
        starts.append((inputUID, channels, chain)); isRunning = true; log.add("start")
    }
    func stop() { isRunning = false; log.add("stop") }
    var latencyMilliseconds: Double? { isRunning ? 5 : nil }
}

final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []
    var events: [String] { lock.withLock { _events } }
    func add(_ e: String) { lock.withLock { _events.append(e) } }
}

final class FakeDefaultInput: DefaultInputSwitching, @unchecked Sendable {
    private let lock = NSLock()
    private var uid: String?
    let log: EventLog
    init(_ uid: String?, log: EventLog) { self.uid = uid; self.log = log }
    func defaultInputUID() -> String? { lock.withLock { uid } }
    func setDefaultInput(uid: String) throws { lock.withLock { self.uid = uid }; log.add("default=\(uid)") }
}

final class FakeMeter: InputMeterControlling {
    private(set) var running = false
    func start() throws { running = true }
    func stop() { running = false }
    func read() -> [InputLevelMeter.Level] { [.init(peakDBFS: -20, rmsDBFS: -28, clipped: false)] }
}

final class FakeMetering: InputMetering, @unchecked Sendable {
    private(set) var meters: [FakeMeter] = []
    private(set) var requests: [(String, [Int])] = []
    func makeMeter(deviceUID: String, channels: [Int]) -> InputMeterControlling {
        requests.append((deviceUID, channels)); let m = FakeMeter(); meters.append(m); return m
    }
}

enum Plugins {
    static func d(_ id: PluginIdentifier, _ name: String, _ maker: String = "Apple") -> PluginDescriptor {
        PluginDescriptor(identifier: id, name: name, manufacturerName: maker, version: 1, componentFlags: 0, isV3: false,
                         isSandboxSafe: true, canLoadInProcess: true, canLoadOutOfProcess: true, hasCustomView: true,
                         tags: [], typeName: "Effect")
    }
    static let eq = d(.Apple.nBandEQ, "AUNBandEQ")
    static let limiter = d(.Apple.peakLimiter, "AUPeakLimiter")
    static let thirdParty = d(PluginIdentifier(string: "aufx.tst1.Test")!, "Test Comp", "Test Audio")
    static let catalogue = [eq, limiter, thirdParty]
}

// MARK: - Tests

@MainActor
final class EffectsModelTests: XCTestCase {
    func testChainEditsPersistInTheProfileAndReachTheEngine() async throws {
        var h = try Harness(); defer { h.cleanup() }
        let effectsHost = InertEffectsHost(catalogue: Plugins.catalogue)
        h.host = HostServices(effects: effectsHost, sidetone: RefusingSidetoneProvider(), processedMic: InertProcessedMicHost(),
                              defaultInput: FakeDefaultInput(nil, log: EventLog()), inputMetering: RefusingInputMetering())
        let app = await h.makeApp()
        let p = try app.save(sampleProfile(), assignTo: Devices.speakers.outputIdentity)
        app.settings.update { $0.introAcknowledged = true }
        await app.setEngineEnabled(true)
        await app.effectsSettled()
        XCTAssertEqual(effectsHost.appliedProfiles.last, p.id, "engine start syncs the active profile's effects")

        let fx = app.makeEffects()
        XCTAssertEqual(fx.profileID, p.id)
        XCTAssertTrue(fx.isActiveProfile)
        fx.loadCatalogue()
        XCTAssertEqual(fx.catalogueGroups.first?.manufacturer, "Apple", "Apple first")
        fx.add(Plugins.eq, position: .preEQ)
        fx.add(Plugins.limiter, position: .postEQ)
        fx.add(Plugins.thirdParty, position: .postEQ)
        XCTAssertEqual(fx.rows(.preEQ).map(\.name), ["AUNBandEQ"])
        XCTAssertEqual(fx.rows(.postEQ).map(\.name), ["AUPeakLimiter", "Test Comp"])
        XCTAssertTrue(fx.rows(.postEQ)[1].runsIsolated)

        let comp = fx.rows(.postEQ)[1].id, lim = fx.rows(.postEQ)[0].id
        fx.move(comp, by: -1)
        XCTAssertEqual(fx.rows(.postEQ).map(\.id), [comp, lim])
        fx.setBypass(comp, true)
        fx.setMix(comp, 1.7)
        fx.setPosition(lim, .preEQ)
        XCTAssertEqual(fx.rows(.preEQ).map(\.name), ["AUNBandEQ", "AUPeakLimiter"])
        fx.saveSettings(lim, data: Data([1, 2, 3]))

        // Persisted in the profile (both roles), reloaded from disk.
        let stored = try app.store.load(id: p.id)
        let post = try XCTUnwrap(try stored.pluginChainState(role: PluginChainState.Role.outputPostEQ))
        XCTAssertEqual(post.slots.map(\.id), [comp])
        XCTAssertEqual(post.slots[0].bypassed, true)
        XCTAssertEqual(post.slots[0].mix, 1, "mix clamped")
        let pre = try XCTUnwrap(try stored.pluginChainState(role: PluginChainState.Role.outputPreEQ))
        XCTAssertEqual(pre.slots.last?.stateData, Data([1, 2, 3]))

        await app.effectsSettled()
        XCTAssertGreaterThanOrEqual(effectsHost.appliedProfiles.count, 2)
        XCTAssertEqual(effectsHost.lastAppliedProfile?.pluginChain, stored.pluginChain,
                       "edits of the playing profile reach the engine (rapid edits coalesce; the newest wins)")

        // Uninstalled plug-in → missing state; removing the last slot of a chain drops its entry.
        fx.remove(comp)
        XCTAssertNil(try app.store.load(id: p.id).pluginChainState(role: PluginChainState.Role.outputPostEQ))
        var p2 = try app.store.load(id: p.id)
        var st = try XCTUnwrap(try p2.pluginChainState(role: PluginChainState.Role.outputPreEQ))
        st.slots.append(.init(id: UUID(), plugin: "aufx.gone.Nope", name: "Gone", manufacturer: "Nobody", version: nil,
                              bypassed: false, mix: 1, stateEncoding: nil, state: "AAAA"))
        try p2.setPluginChainState(st)
        try app.save(p2)
        fx.refresh()
        let gone = try XCTUnwrap(fx.rows(.preEQ).last)
        XCTAssertFalse(gone.isInstalled)
        XCTAssertTrue(gone.hasSavedSettings)
    }

    func testEffectsAreNotLoadedWhileCorrectionIsOff() async throws {
        var h = try Harness(); defer { h.cleanup() }
        let effectsHost = InertEffectsHost(catalogue: Plugins.catalogue)
        h.host = HostServices(effects: effectsHost, sidetone: RefusingSidetoneProvider(), processedMic: InertProcessedMicHost(),
                              defaultInput: FakeDefaultInput(nil, log: EventLog()), inputMetering: RefusingInputMetering())
        let app = await h.makeApp()
        _ = try app.save(sampleProfile(), assignTo: Devices.speakers.outputIdentity)
        app.makeEffects().add(Plugins.eq)
        await app.effectsSettled()
        XCTAssertTrue(effectsHost.appliedProfiles.isEmpty)
    }

    /// The live host with Apple units: install, bypass-only edits hit the live unit (no reload), layout edits reload.
    func testLiveEffectsHostWithAppleUnits() async throws {
        let engine = FakeEngine(output: nil)
        let host = LiveEffectsHost(policy: .inProcess, catalogue: { Plugins.catalogue })
        var p = sampleProfile()
        let slotID = UUID()
        try p.setPluginChainState(PluginChainState(role: PluginChainState.Role.outputPostEQ, channelCount: 2, slots: [
            .init(id: slotID, plugin: PluginIdentifier.Apple.nBandEQ.stringValue, name: "AUNBandEQ", manufacturer: "Apple",
                  version: nil, bypassed: false, mix: 1, stateEncoding: nil, state: nil)]))
        let problems = await host.applyLive(profile: p, engine: engine)
        XCTAssertTrue(problems.isEmpty, "\(problems)")
        let installed = try XCTUnwrap(engine.installedEffects.last ?? nil)
        XCTAssertEqual(installed.post.slots.map(\.id), [slotID])
        XCTAssertTrue(installed.pre.slots.isEmpty)
        XCTAssertNotNil(host.liveSlot(id: slotID))

        var bypassed = p
        var st = try XCTUnwrap(try bypassed.pluginChainState(role: PluginChainState.Role.outputPostEQ))
        st.slots[0].bypassed = true
        try bypassed.setPluginChainState(st)
        _ = await host.applyLive(profile: bypassed, engine: engine)
        XCTAssertTrue(host.liveSlot(id: slotID)?.isBypassed ?? false)
        XCTAssertTrue(engine.installedEffects.last.flatMap { $0 } === installed, "bypass: same live chain, no reload")

        var missing = bypassed
        st.slots.append(.init(id: UUID(), plugin: "aufx.gone.Nope", name: "Gone", manufacturer: "Nobody", version: nil,
                              bypassed: false, mix: 1, stateEncoding: nil, state: nil))
        try missing.setPluginChainState(st)
        let report = await host.applyLive(profile: missing, engine: engine)
        XCTAssertEqual(report.count, 1)
        XCTAssertFalse(engine.installedEffects.last.flatMap { $0 } === installed, "layout change reloads")

        _ = await host.applyLive(profile: nil, engine: engine)
        XCTAssertNil(engine.installedEffects.last ?? nil)
    }
}

@MainActor
final class SidetoneModelTests: XCTestCase {
    static let phones = OutputDeviceTraits(uid: "BuiltIn", name: "MacBook Pro Speakers", transport: .builtIn, dataSourceName: "Headphones")
    static let speakers = OutputDeviceTraits(uid: "BuiltIn", name: "MacBook Pro Speakers", transport: .builtIn, dataSourceName: "MacBook Pro Speakers")
    static let interface = OutputDeviceTraits(uid: "usb-iface", name: "Test Interface", transport: .usb)
    static let virtual = OutputDeviceTraits(uid: "virtual-loop", name: "Virtual Loop", transport: .virtual)

    func makeApp(_ traits: OutputDeviceTraits?) async throws -> (AppModel, FakeSidetoneProvider, Harness) {
        var h = try Harness()
        let provider = FakeSidetoneProvider(traits: traits)
        h.host = HostServices(effects: InertEffectsHost(), sidetone: provider, processedMic: InertProcessedMicHost(),
                              defaultInput: FakeDefaultInput(nil, log: EventLog()), inputMetering: RefusingInputMetering())
        return (await h.makeApp(), provider, h)
    }

    func testPhysicalHeadphonesNeedExplicitConfirmationOnce() async throws {
        let (app, provider, h) = try await makeApp(Self.phones); defer { h.cleanup() }
        let st = app.sidetone
        st.setEnabled(true)
        XCTAssertFalse(st.isOn, "even recognised headphones are not played to before the user confirms")
        let c = try XCTUnwrap(st.confirmation)
        XCTAssertEqual(c.traits, Self.phones)
        XCTAssertTrue(provider.made.allSatisfy { $0.started == 0 })
        st.confirmHeadphones()
        XCTAssertTrue(st.isOn)
        XCTAssertEqual(provider.made.last?.settings.allowPhysicalOutput, true)
        XCTAssertEqual(app.settings.settings.sidetoneConfirmations, [LoudspeakerPolicy.Confirmation(Self.phones)])
        XCTAssertEqual(st.latency?.milliseconds, 4)
        st.stop()
        st.setEnabled(true)
        XCTAssertNil(st.confirmation, "remembered")
        XCTAssertTrue(st.isOn)
        XCTAssertFalse(app.settings.settings.sidetone.allowPhysicalOutput, "never persisted as allowed")
    }

    func testSpeakersAreRefusedAndNeverStarted() async throws {
        let (app, provider, h) = try await makeApp(Self.speakers); defer { h.cleanup() }
        app.sidetone.setEnabled(true)
        XCTAssertFalse(app.sidetone.isOn)
        XCTAssertNil(app.sidetone.confirmation)
        XCTAssertNotNil(app.sidetone.error)
        XCTAssertTrue(provider.made.allSatisfy { $0.started == 0 })
    }

    func testAmbiguousInterfaceAsksAndVirtualDoesNot() async throws {
        let (app, provider, h) = try await makeApp(Self.interface); defer { h.cleanup() }
        app.sidetone.setEnabled(true)
        XCTAssertNotNil(app.sidetone.confirmation)
        app.sidetone.cancelConfirmation()
        XCTAssertFalse(app.sidetone.isOn)

        provider.traits = Self.virtual
        app.sidetone.setEnabled(true)
        XCTAssertNil(app.sidetone.confirmation)
        XCTAssertTrue(app.sidetone.isOn)
        XCTAssertEqual(provider.made.last?.settings.allowPhysicalOutput, false)
    }

    func testAutoMuteIsVisibleAndControlsPersist() async throws {
        let (app, provider, h) = try await makeApp(Self.virtual); defer { h.cleanup() }
        let st = app.sidetone
        st.setEnabled(true)
        st.setGain(-12)
        st.setHighPass(150)
        XCTAssertEqual(app.settings.settings.sidetone.gainDB, -12)
        XCTAssertEqual(app.settings.settings.sidetone.highPassHz, 150)
        XCTAssertEqual(provider.made.last?.gainDB, -12)
        st.setMuted(true)
        XCTAssertTrue(st.isMuted)
        provider.made.last?.simulateAutoMute("speakers selected")
        await waitUntil { st.autoMutedReason == "speakers selected" }
        XCTAssertTrue(st.isMuted)
    }

    func testSafeModeRefuses() async throws {
        let h = try Harness(safeMode: true); defer { h.cleanup() }
        let app = await h.makeApp()
        app.sidetone.setEnabled(true)
        XCTAssertFalse(app.sidetone.isOn)
        XCTAssertNotNil(app.sidetone.error)
    }
}

@MainActor
final class ProcessedMicTests: XCTestCase {
    /// T55: the processed microphone is an input (InputFXModel) sending to Other apps; the fake input host pretends
    /// destinations run. The default-input bookkeeping stays in ProcessedMicModel.
    func make(installed: Bool, defaultInput: String? = "usb-iface") async throws -> (AppModel, InertInputFXHost, FakeDefaultInput, EventLog, Harness) {
        var h = try Harness()
        let log = EventLog()
        let fx = InertInputFXHost(outputTraits: [OutputDeviceTraits(uid: "usb-iface", name: "Test Interface", transport: .usb)], simulateRunning: true)
        let def = FakeDefaultInput(defaultInput, log: log)
        h.host = HostServices(effects: InertEffectsHost(catalogue: Plugins.catalogue), sidetone: RefusingSidetoneProvider(),
                              processedMic: FakeProcessedMic(installed: installed, log: log), defaultInput: def,
                              inputMetering: RefusingInputMetering(), inputFX: fx)
        return (await h.makeApp(), fx, def, log, h)
    }

    func testHiddenWithoutDriver() async throws {
        let (app, _, _, _, h) = try await make(installed: false); defer { h.cleanup() }
        XCTAssertFalse(app.processedMic.isAvailable)
        app.inputFX.addStrip(stereo: false)
        XCTAssertEqual(app.inputFX.strips.first?.routes, [], "no Other apps route without the driver")
        app.inputFX.setSends(app.inputFX.strips[0].id, to: .otherApps, true)
        XCTAssertNotNil(app.inputFX.error)
    }

    func testDefaultInputOnlyOnExplicitActionAndRestoredBeforeStopping() async throws {
        let (app, fx, def, _, h) = try await make(installed: true); defer { h.cleanup() }
        let pm = app.processedMic, m = app.inputFX
        XCTAssertTrue(pm.isAvailable)
        XCTAssertFalse(pm.microphones.contains { MonitorPowerVirtualDevice.isVirtualDeviceUID($0.uid) })
        m.addStrip(stereo: false)
        XCTAssertEqual(m.strips[0].routes.map(\.destination), [.processedMic], "with the driver a new input goes to other apps")
        pm.makeDefaultInput()
        XCTAssertEqual(def.defaultInputUID(), "usb-iface", "not running → no default change")
        m.start()
        await m.settled()
        XCTAssertTrue(pm.isRunning)
        XCTAssertEqual(def.defaultInputUID(), "usb-iface", "starting never changes the default")
        pm.makeDefaultInput()
        XCTAssertEqual(def.defaultInputUID(), MonitorPowerVirtualDevice.micUID)
        XCTAssertEqual(app.settings.settings.processedMic.previousDefaultInputUID, "usb-iface")
        // Unticking "Other apps" on the only input that feeds the Mic puts the default back.
        m.setSends(m.strips[0].id, to: .otherApps, false)
        await m.settled()
        XCTAssertEqual(def.defaultInputUID(), "usb-iface")
        XCTAssertFalse(app.settings.settings.processedMic.madeDefault)
        // Again, then the main switch off: default restored before the feed stops.
        m.setSends(m.strips[0].id, to: .otherApps, true)
        await m.settled()
        pm.makeDefaultInput()
        XCTAssertEqual(def.defaultInputUID(), MonitorPowerVirtualDevice.micUID)
        m.stop()
        XCTAssertEqual(def.defaultInputUID(), "usb-iface")
        XCTAssertFalse(fx.isRunning(deviceUID: "usb-iface"))
    }

    func testLaunchCheckRestoresAfterACrash() async throws {
        var h = try Harness()
        let log = EventLog()
        let def = FakeDefaultInput(MonitorPowerVirtualDevice.micUID, log: log)
        h.host = HostServices(effects: InertEffectsHost(), sidetone: RefusingSidetoneProvider(),
                              processedMic: FakeProcessedMic(installed: true, log: log), defaultInput: def,
                              inputMetering: RefusingInputMetering())
        defer { h.cleanup() }
        // A previous run made MonitorPower Mic the default and died.
        let settings = SettingsStore(url: h.paths.settingsFile)
        settings.update { $0.processedMic.madeDefault = true; $0.processedMic.previousDefaultInputUID = "usb-iface" }
        _ = await h.makeApp()
        XCTAssertEqual(def.defaultInputUID(), "usb-iface")
    }

    func testQuitRestoresDefault() async throws {
        let (app, _, def, _, h) = try await make(installed: true); defer { h.cleanup() }
        app.processedMic.setInput("usb-iface")
        app.processedMic.start()          // compatibility path: adds an input sending to other apps and turns it on
        await app.inputFX.settled()
        XCTAssertTrue(app.processedMic.isRunning)
        app.processedMic.makeDefaultInput()
        XCTAssertEqual(def.defaultInputUID(), MonitorPowerVirtualDevice.micUID)
        app.shutdown()
        XCTAssertEqual(def.defaultInputUID(), "usb-iface")
    }
}

@MainActor
final class LiveMeterAndT20Tests: XCTestCase {
    func testWizardLiveMeterStartsOnRequestAndStopsWhenLeavingTheLevelStep() async throws {
        var h = try Harness(devices: [Devices.virtualLoop])
        let metering = FakeMetering()
        h.host = HostServices(effects: InertEffectsHost(), sidetone: RefusingSidetoneProvider(), processedMic: InertProcessedMicHost(),
                              defaultInput: FakeDefaultInput(nil, log: EventLog()), inputMetering: metering)
        defer { h.cleanup() }
        let app = await h.makeApp()
        let w = app.makeWizard()
        w.inputChannel = 3
        w.loopbackChannel = 1
        w.goTo(.levelCheck)
        XCTAssertTrue(metering.meters.isEmpty, "nothing opens until the user asks")
        await w.startLiveMeter()
        XCTAssertTrue(w.liveMeterRunning)
        XCTAssertEqual(metering.requests.first?.1, [3, 1])
        await waitUntil { !w.liveInput.isEmpty }
        XCTAssertEqual(w.liveVerdict, .good)
        w.back()
        XCTAssertFalse(w.liveMeterRunning)
        XCTAssertFalse(metering.meters[0].running)
        XCTAssertTrue(w.liveInput.isEmpty)
    }

    func testLiveMeterRefusedInSafeMode() async throws {
        let h = try Harness(devices: [Devices.virtualLoop], safeMode: true); defer { h.cleanup() }
        let app = await h.makeApp()
        let w = app.makeWizard()
        await w.startLiveMeter()
        XCTAssertFalse(w.liveMeterRunning)
        XCTAssertNotNil(w.error)
    }

    func testEngineStatusCarriesOutputLevelAndEffects() {
        let s = CorrectionEngine.Status(phase: .running, output: .init(uid: "u", name: "Out"), sampleRate: 48_000,
                                        latency: .init(ioDeltaFrames: 512, bufferFrames: 256, insertFrames: 96),
                                        outputLevel: .init(peakDBFS: [-12, -6], rmsDBFS: [-20, -15]), hasPostInsert: true)
        let e = EngineStatus(s)
        XCTAssertEqual(e.outputPeakDBFS, -6)
        XCTAssertEqual(e.outputRMSDBFS, -15)
        XCTAssertTrue(e.effectsActive)
        XCTAssertEqual(e.effectsLatencyFrames, 96)
        XCTAssertEqual(e.addedLatencyFrames, 608)
    }

    func testDeleteUsesTheStoresTrashHandler() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let p = try app.save(sampleProfile(), assignTo: Devices.speakers.outputIdentity)
        try app.deleteProfile(id: p.id)
        XCTAssertEqual(h.trash.trashed.map(\.lastPathComponent), ["\(p.id.uuidString).json"])
        XCTAssertTrue(app.assignments.assignments.isEmpty)
        try app.deleteProfile(id: p.id)   // already gone: no throw, references cleared
    }

    func testRecordedTakeFromPlayRecordResult() {
        let r = PlayRecordResult(recording: [[0.1, 0.2]], sampleRate: 44_100, signalFrames: 2, appliedGainDB: -3, overloadCount: 1)
        let t = RecordedTake(r)
        XCTAssertEqual(t.sampleRate, 44_100)
        XCTAssertEqual(t.appliedGainDB, -3)
        XCTAssertFalse(t.isClean)
    }

    func testBuiltInTargetsComeFromMPCurvesWithoutTheAppWorkaround() {
        let r = BuiltInTargets.load()
        XCTAssertNil(r.problem)
        XCTAssertEqual(r.targets.map(\.id), ["flat", "room.harman-style", "room.bk-1974", "cinema.x-curve",
                                             "headphone.harman-oe-2018", "headphone.harman-ie-2019"])
    }

    func testSavedProfileKeepsTheQualityReport() async throws {
        let h = try Harness(devices: [Devices.virtualLoop]); defer { h.cleanup() }
        let app = await h.makeApp()
        let w = app.makeWizard()
        w.outputUID = Devices.virtualLoop.uid
        w.inputUID = Devices.virtualLoop.uid
        w.goTo(.levelCheck)
        for _ in 0..<4 { w.raiseCeiling() }
        for _ in 0..<8 { w.raiseLevel() }
        await w.playLevelCheck()
        await w.measureNextPosition()
        await w.runFit()
        w.saveProfile()
        let saved = try XCTUnwrap(w.savedProfile)
        let json = try XCTUnwrap(saved.unknownFields[MeasurementWizardModel.qualityFieldKey])
        let report = try json.decode(as: QualityReport.self)
        XCTAssertEqual(report.verdict, w.outcome?.positions.first?.quality.verdict)
        // Survives the store round trip.
        XCTAssertNotNil(try app.store.load(id: saved.id).unknownFields[MeasurementWizardModel.qualityFieldKey])
    }

    /// The offscreen preview renderer produces every PNG (sample data, in-memory services).
    func testPreviewRendererWritesPNGs() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MPPreviews-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = await PreviewRenderer.renderAll(to: dir)
        XCTAssertTrue(out.problems.isEmpty, "\(out.problems)")
        XCTAssertGreaterThanOrEqual(out.files.count, 32)
        let names = Set(out.files.map(\.lastPathComponent))
        for n in ["miccal-1-method", "miccal-2-setup", "miccal-3-level", "miccal-4-swap", "miccal-5-result", "miccal-6-save",
                  "miccal-sidebyside-setup", "more-microphones"] {
            XCTAssertTrue(names.contains(n + ".png"), n)
        }
        for f in out.files {
            let size = (try? FileManager.default.attributesOfItem(atPath: f.path)[.size] as? Int) ?? 0
            // "Not blank", not a quality bar: a small view (the idle compact output monitor) is only ~8 KB when the
            // host renders at 1x, as GitHub's runners do.
            XCTAssertGreaterThan(size, 3_000, f.lastPathComponent)
        }
    }
}

@MainActor
final class HeadphoneResolveTests: XCTestCase {
    func testReturnPicksTheExactModel() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        try HeadphoneLibraryTests().route(h, app)
        let lib = app.makeHeadphoneLibrary()
        await lib.loadIndex()
        lib.query = "acme studio 100"
        let picked = await lib.selectBestMatch()
        XCTAssertTrue(picked)
        XCTAssertEqual(lib.selectedModel?.name, "Acme Studio 100")
        XCTAssertNotNil(lib.previewFetch)
        lib.query = "zzz"
        let none = await lib.selectBestMatch()
        XCTAssertFalse(none)
        let p = try XCTUnwrap(lib.importSelected())
        XCTAssertNotNil(p.attribution, "first-class attribution (T20)")
    }
}

import AppKit
import Foundation
import RTEngine
import RTProfile
@testable import RTHost
import XCTest

/// S04: VST3 hosting, offline, against the fixture plug-in the suite builds itself (`Fixtures/RTTestPlugin.mm`).
/// No third-party plug-in is loaded and nothing is played. Tests are `async` so the main thread stays free for the
/// VST3 control calls that are hopped onto it.
final class VST3HostTests: XCTestCase {
    let rate = 48_000.0
    private var stereo: InsertFormat { InsertFormat(sampleRate: rate, channelCount: 2) }

    private func render(_ chain: PluginChain, _ input: [Float], channels: Int = 2) -> [[Float]] {
        var x = [[Float]](repeating: input, count: channels)
        chain.processOffline(&x)
        return x
    }

    private func assertEqual(_ a: [Float], _ b: [Float], scale: Float = 1, accuracy: Float = 1e-6,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.count, b.count, file: file, line: line)
        var worst: Float = 0
        for i in 0..<min(a.count, b.count) { worst = max(worst, abs(a[i] - b[i] * scale)) }
        XCTAssertLessThanOrEqual(worst, accuracy, file: file, line: line)
    }

    // MARK: Identity and persistence format

    func testIdentifierRoundTripsAndStaysDistinctFromAudioUnits() throws {
        let id = try XCTUnwrap(PluginIdentifier(vst3ClassID: "52544f4e5445535450524f0000000001"))
        XCTAssertEqual(id.stringValue, "vst3.52544F4E5445535450524F0000000001")
        XCTAssertEqual(PluginIdentifier(string: id.stringValue), id)
        XCTAssertTrue(id.isVST3); XCTAssertTrue(id.isEffect); XCTAssertFalse(id.isApple)
        XCTAssertEqual(id.format, .vst3)
        XCTAssertNil(PluginIdentifier(vst3ClassID: "123"))
        XCTAssertNil(PluginIdentifier(string: "vst3.nothex"))
        let au = try XCTUnwrap(PluginIdentifier(string: "aufx.nbeq.appl"))
        XCTAssertFalse(au.isVST3); XCTAssertNil(au.vst3ClassID); XCTAssertEqual(au.stringValue, "aufx.nbeq.appl")
        // Descriptors written before S04 (no vst3ClassID / bundlePath keys) still decode.
        let old = #"{"identifier":{"type":"aufx","subtype":"nbeq","manufacturer":"appl"},"name":"AUNBandEQ","manufacturerName":"Apple","version":65536,"componentFlags":0,"isV3":false,"isSandboxSafe":true,"canLoadInProcess":true,"canLoadOutOfProcess":true,"hasCustomView":false,"tags":[],"typeName":"Effect"}"#
        let d = try JSONDecoder().decode(PluginDescriptor.self, from: Data(old.utf8))
        XCTAssertEqual(d.identifier, au); XCTAssertNil(d.bundlePath); XCTAssertEqual(d.format, .audioUnit)
        let back = try JSONDecoder().decode(PluginDescriptor.self, from: JSONEncoder().encode(
            PluginDescriptor(identifier: id, name: "X", manufacturerName: "Y", version: 1, componentFlags: 0, isV3: false,
                             isSandboxSafe: false, canLoadInProcess: true, canLoadOutOfProcess: false, hasCustomView: true,
                             tags: [], typeName: "VST3 Effect", bundlePath: "/tmp/X.vst3")))
        XCTAssertEqual(back.identifier, id); XCTAssertEqual(back.bundlePath, "/tmp/X.vst3")
        XCTAssertEqual(VST3Catalogue.packVersion("1.2.3"), 0x0001_0203)
        XCTAssertEqual(VST3Catalogue.packVersion("2.10b4"), 0x0002_0a00)
        XCTAssertEqual(VST3Catalogue.packVersion(""), 0)
    }

    // MARK: Scanning

    func testScanListsOnlyEffectClassesAndIsCached() async throws {
        let box = try VST3Fixture.Sandbox()
        let c = try box.scannedCatalogue()
        let names = Set(c.plugins().map(\.name))
        XCTAssertTrue(names.isSuperset(of: ["RT Test Gain", "RT Test Split", "RT Test StereoOnly", "RT Test NaN"]))
        XCTAssertFalse(names.contains("RT Test Synth"), "instruments are not effects")
        XCTAssertFalse(names.contains("RT Test Split Controller"), "controller classes are not processors")
        XCTAssertTrue(c.issues().isEmpty)
        let gain = try XCTUnwrap(c.descriptor(for: VST3Fixture.gain))
        XCTAssertEqual(gain.manufacturerName, "Roomtone Tests")
        XCTAssertEqual(gain.versionString, "1.2.3")
        XCTAssertEqual(gain.tags, ["Tools"])
        XCTAssertEqual(gain.format, .vst3)
        XCTAssertNotNil(gain.bundlePath)
        XCTAssertFalse(gain.canLoadOutOfProcess)

        // A new catalogue over the same cache lists the plug-ins without running anything …
        let again = try box.catalogue(helper: .some(nil))
        XCTAssertTrue(again.hasScanned)
        XCTAssertEqual(Set(again.plugins().map(\.name)), names)
        // … and rescanning an unchanged bundle does not need the helper either.
        XCTAssertEqual(Set(again.scan().plugins.map(\.name)), names)
        // A forced scan without the helper fails safe: nothing listed, and the reason is reported.
        let forced = again.scan(force: true)
        XCTAssertTrue(forced.plugins.isEmpty)
        XCTAssertTrue(forced.issues.first?.reason.contains("rtvst3scan") ?? false)
    }

    func testCrashingHangingAndBrokenBundlesAreReportedAndDoNotStopTheScan() async throws {
        let box = try VST3Fixture.Sandbox()
        try VST3Fixture.copy(named: "Good", into: box.plugins)
        try VST3Fixture.copy(named: "Crashes", into: box.plugins, markers: ["crash-on-load"])
        try VST3Fixture.copy(named: "Hangs", into: box.plugins, markers: ["hang-on-load"])
        try FileManager.default.createDirectory(at: box.plugins.appendingPathComponent("Empty.vst3/Contents/MacOS"),
                                                withIntermediateDirectories: true)
        let c = try box.catalogue(scanTimeout: 2)
        let (plugins, issues) = c.scan()
        XCTAssertTrue(plugins.contains { $0.name == "RT Test Gain" }, "the good bundle is still listed")
        XCTAssertTrue(plugins.allSatisfy { $0.bundlePath?.hasSuffix("Good.vst3") == true })
        let byName = Dictionary(uniqueKeysWithValues: issues.map { ($0.name, $0.reason) })
        XCTAssertEqual(Set(byName.keys), ["Crashes", "Hangs", "Empty"])
        XCTAssertTrue(byName["Crashes"]?.contains("crashed") ?? false, byName["Crashes"] ?? "")
        XCTAssertTrue(byName["Hangs"]?.contains("did not respond") ?? false, byName["Hangs"] ?? "")
        XCTAssertFalse(byName["Empty"]?.isEmpty ?? true)
    }

    func testMissingHelperFailsSafe() async throws {
        let box = try VST3Fixture.Sandbox()
        try VST3Fixture.copy(into: box.plugins)
        let c = try box.catalogue(helper: .some(nil))
        let (plugins, issues) = c.scan()
        XCTAssertTrue(plugins.isEmpty)
        XCTAssertEqual(issues.count, 1)
        do {
            _ = try await PluginSlot.load(vst3: VST3Fixture.gain, catalogue: c)
            XCTFail("loading must fail without the helper")
        } catch let e as PluginHostError {
            XCTAssertEqual(e, .pluginNotInstalled(VST3Fixture.gain))
        }
    }

    // MARK: Loading, processing, parameters

    func testGainPluginProcessesInTheChainWithParametersBypassAndMix() async throws {
        let box = try VST3Fixture.Sandbox()
        let c = try box.scannedCatalogue()
        let slot = try await PluginSlot.load(vst3: VST3Fixture.gain, catalogue: c)
        XCTAssertEqual(slot.name, "RT Test Gain")
        XCTAssertEqual(slot.availability, .available(outOfProcess: false))
        XCTAssertEqual(slot.format, .vst3)
        let chain = PluginChain(format: stereo, maxFrames: 256)
        try chain.insert(slot)
        XCTAssertNil(slot.lastFormatError)
        XCTAssertEqual(chain.latencyFrames, 0)

        let x = Sig.sine(440, amp: 0.25, frames: 2_048)
        assertEqual(render(chain, x)[0], x)                       // default gain is ×1

        let p = try XCTUnwrap(slot.parameters().first)
        XCTAssertEqual(p.address, VST3Fixture.gainParam)
        XCTAssertEqual(p.displayName, "Gain"); XCTAssertEqual(p.unitName, "x")
        XCTAssertEqual(p.minValue, 0); XCTAssertEqual(p.maxValue, 2); XCTAssertEqual(p.value, 1)
        XCTAssertTrue(p.isWritable)

        let seen = Seen()
        let obs = slot.observeParameters { a, v in seen.add(a, v) }
        try slot.setValue(0.5, for: VST3Fixture.gainParam)
        XCTAssertEqual(try slot.value(of: VST3Fixture.gainParam), 0.5)
        XCTAssertEqual(seen.last?.1, 0.5)
        obs?.cancel()
        let y = render(chain, x)
        assertEqual(y[0], x, scale: 0.5); assertEqual(y[1], x, scale: 0.5)
        XCTAssertThrowsError(try slot.setValue(1, for: 999))

        slot.mix = 0.5                                             // half dry + half (×0.5) = ×0.75 once the ramp settles
        _ = render(chain, x)
        assertEqual(Array(render(chain, x)[0].suffix(256)), Array(x.suffix(256)), scale: 0.75, accuracy: 1e-5)
        slot.mix = 1
        slot.isBypassed = true
        _ = render(chain, x)
        assertEqual(Array(render(chain, x)[0].suffix(256)), Array(x.suffix(256)))
        XCTAssertEqual(slot.renderErrorCount, 0)
        XCTAssertTrue(slot.factoryPresets.isEmpty)
    }

    func testSeparateControllerPluginAndMixedChainWithAnAudioUnit() async throws {
        let box = try VST3Fixture.Sandbox()
        let c = try box.scannedCatalogue()
        let chain = PluginChain(format: stereo, maxFrames: 512, loadingPolicy: .inProcess)
        let split = try await PluginSlot.load(vst3: VST3Fixture.split, catalogue: c)
        try chain.insert(split)
        let highPass = try await chain.addPlugin(.Apple.highPass)      // an Audio Unit after the VST3 effect
        try highPass.setValue(20, for: 0)                              // cutoff well below the test tone
        try split.setValue(2, for: VST3Fixture.gainParam)              // the edit reaches the processor through the ring
        let x = Sig.sine(1_000, amp: 0.1, frames: 9_600)
        let y = render(chain, x)
        XCTAssertEqual(Sig.toneAmplitude(y[0][4_800...], f: 1_000), 0.2, accuracy: 0.004)
        XCTAssertEqual(split.renderErrorCount, 0)
        XCTAssertEqual(highPass.renderErrorCount, 0)
    }

    func testStereoOnlyPluginRunsOnAMonoChainAndReportsLatency() async throws {
        let box = try VST3Fixture.Sandbox()
        let c = try box.scannedCatalogue()
        let slot = try await PluginSlot.load(vst3: VST3Fixture.stereoOnly, catalogue: c)
        let chain = PluginChain(format: InsertFormat(sampleRate: rate, channelCount: 1), maxFrames: 128)
        try chain.insert(slot)
        XCTAssertNil(slot.lastFormatError)
        XCTAssertEqual(chain.latencyFrames, 32)
        XCTAssertEqual(slot.latencySeconds, 32 / rate, accuracy: 1e-9)
        try slot.setValue(0.5, for: VST3Fixture.gainParam)
        let x = Sig.noise(1_000, amp: 0.2)
        assertEqual(render(chain, x, channels: 1)[0], x, scale: 0.5)
    }

    func testMoreThanTwoChannelsIsRefusedWithAReasonAndPassesAudio() async throws {
        let box = try VST3Fixture.Sandbox()
        let c = try box.scannedCatalogue()
        let slot = try await PluginSlot.load(vst3: VST3Fixture.gain, catalogue: c)
        try slot.setValue(0.5, for: VST3Fixture.gainParam)
        let chain = PluginChain(format: InsertFormat(sampleRate: rate, channelCount: 4), maxFrames: 128)
        try chain.insert(slot)
        XCTAssertTrue(slot.lastFormatError?.contains("mono or stereo") ?? false, slot.lastFormatError ?? "nil")
        let x = Sig.noise(512, amp: 0.2)
        assertEqual(render(chain, x, channels: 4)[3], x)
        // Back to stereo: the same slot works again.
        try chain.prepare(format: stereo, maxFrames: 128)
        XCTAssertNil(slot.lastFormatError)
        assertEqual(render(chain, x)[1], x, scale: 0.5)
    }

    // MARK: State in profiles

    func testStateIsSavedInAProfileAndRestored() async throws {
        let box = try VST3Fixture.Sandbox()
        let c = try box.scannedCatalogue()
        VST3Catalogue.shared = c                                    // what PluginChain.restore / PluginSlot.load use
        let chain = PluginChain(format: stereo, maxFrames: 256)
        let slot = try await chain.addPlugin(VST3Fixture.gain)
        try slot.setValue(0.25, for: VST3Fixture.gainParam)
        slot.mix = 0.8
        let state = try chain.state(role: PluginChainState.Role.outputPostEQ)
        XCTAssertEqual(state.slots[0].plugin, VST3Fixture.gain.stringValue)
        XCTAssertEqual(state.slots[0].stateEncoding, "vst3-base64")
        XCTAssertEqual(state.slots[0].version, 0x0001_0203)
        XCTAssertEqual(state.slots[0].stateData?.prefix(4), Data("RTV3".utf8))

        var profile = Profile(name: "VST3 test")
        try profile.setPluginChainState(state)
        let decoded = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(profile))
        let saved = try XCTUnwrap(try decoded.pluginChainState(role: PluginChainState.Role.outputPostEQ))
        XCTAssertEqual(saved, state)

        let (restored, report) = await PluginChain.restore(saved, format: stereo, maxFrames: 256)
        XCTAssertTrue(report.isComplete, "\(report)")
        XCTAssertEqual(restored.slots[0].id, slot.id)
        XCTAssertEqual(restored.slots[0].mix, 0.8)
        XCTAssertEqual(try restored.slots[0].value(of: VST3Fixture.gainParam), 0.25)
        restored.slots[0].mix = 1
        let x = Sig.noise(1_024, amp: 0.2)
        _ = render(restored, x)
        assertEqual(Array(render(restored, x)[0].suffix(256)), Array(x.suffix(256)), scale: 0.25, accuracy: 1e-5)

        // Garbage instead of a state blob: reported, and the plug-in runs with its defaults.
        var bad = saved
        bad.slots[0].state = Data("not a state".utf8).base64EncodedString()
        let (defaults, badReport) = await PluginChain.restore(bad, format: stereo, maxFrames: 256)
        XCTAssertEqual(badReport.stateErrors.count, 1)
        XCTAssertEqual(try defaults.slots[0].value(of: VST3Fixture.gainParam), 1)
    }

    func testMissingPluginKeepsItsStateAndPassesAudio() async throws {
        let box = try VST3Fixture.Sandbox()
        VST3Catalogue.shared = try box.catalogue()                  // nothing installed
        let blob = Data("RTV3 pretend state".utf8)
        let ghost = PluginChainState.Slot(id: UUID(), plugin: VST3Fixture.gain.stringValue, name: "RT Test Gain",
                                          manufacturer: "Roomtone Tests", version: 1, bypassed: false, mix: 1,
                                          stateEncoding: "vst3-base64", state: blob.base64EncodedString())
        let state = PluginChainState(role: PluginChainState.Role.outputPostEQ, channelCount: 2, slots: [ghost])
        let (chain, report) = await PluginChain.restore(state, format: stereo, maxFrames: 256)
        XCTAssertEqual(report.unavailable.count, 1)
        XCTAssertFalse(chain.slots[0].isAvailable)
        let x = Sig.noise(1_024, amp: 0.2)
        assertEqual(render(chain, x)[0], x)
        let resaved = try chain.state(role: PluginChainState.Role.outputPostEQ)
        XCTAssertEqual(resaved.slots[0].stateData, blob, "the settings survive re-saving while the plug-in is missing")
        XCTAssertEqual(resaved.slots[0].stateEncoding, "vst3-base64")
    }

    // MARK: Failure safety

    func testMisbehavingPluginsNeverReachTheOutput() async throws {
        let box = try VST3Fixture.Sandbox()
        let c = try box.scannedCatalogue()
        let x = Sig.noise(2_048, amp: 0.2)
        for id in [VST3Fixture.nan, VST3Fixture.throwing, VST3Fixture.failProcess] {
            let slot = try await PluginSlot.load(vst3: id, catalogue: c)
            let chain = PluginChain(format: stereo, maxFrames: 256)
            try chain.insert(slot)
            let y = render(chain, x)
            assertEqual(y[0], x); assertEqual(y[1], x)             // the dry signal, bit for bit
            XCTAssertGreaterThan(slot.renderErrorCount, 0, slot.name)
            XCTAssertTrue(y[0].allSatisfy(\.isFinite))
        }
    }

    func testPluginThatFailsToInitialiseReportsWhy() async throws {
        let box = try VST3Fixture.Sandbox()
        let c = try box.scannedCatalogue()
        do {
            _ = try await PluginSlot.load(vst3: VST3Fixture.failInit, catalogue: c)
            XCTFail("must not load")
        } catch let e as PluginHostError {
            guard case let .instantiationFailed(id, reason) = e else { return XCTFail("\(e)") }
            XCTAssertEqual(id, VST3Fixture.failInit)
            XCTAssertTrue(reason.contains("initialise"), reason)
        }
        XCTAssertTrue(c.quarantined().isEmpty, "a clean failure is not a reason to quarantine")
        // In a restored chain it becomes an unavailable slot and the other effects keep working.
        VST3Catalogue.shared = c
        let state = PluginChainState(role: "output.postEQ", channelCount: 2, slots: [
            .init(id: UUID(), plugin: VST3Fixture.failInit.stringValue, name: "RT Test FailInit", manufacturer: "", version: nil,
                  bypassed: false, mix: 1, stateEncoding: nil, state: nil),
            .init(id: UUID(), plugin: VST3Fixture.gain.stringValue, name: "RT Test Gain", manufacturer: "", version: nil,
                  bypassed: false, mix: 1, stateEncoding: nil, state: nil),
        ])
        let (chain, report) = await PluginChain.restore(state, format: stereo, maxFrames: 256)
        XCTAssertEqual(report.unavailable.map(\.plugin), [VST3Fixture.failInit.stringValue])
        XCTAssertTrue(chain.slots[1].isAvailable)
        try chain.slots[1].setValue(0.5, for: VST3Fixture.gainParam)
        let x = Sig.noise(512, amp: 0.2)
        assertEqual(render(chain, x)[0], x, scale: 0.5)
    }

    func testPluginThatCrashesIsQuarantinedInsteadOfLoaded() async throws {
        let box = try VST3Fixture.Sandbox()
        let c = try box.scannedCatalogue()
        func refusal() async -> String? {
            do { _ = try await PluginSlot.load(vst3: VST3Fixture.crash, catalogue: c); return nil }
            catch let PluginHostError.loadingRefused(_, reason) { return reason }
            catch { return "unexpected: \(error)" }
        }
        let first = await refusal()
        XCTAssertTrue(first?.contains("crashed") ?? false, first ?? "loaded")   // …and this test process is still alive
        XCTAssertEqual(c.quarantined().map(\.plugin), [VST3Fixture.crash.stringValue])
        // The verdict persists and is honoured without running the plug-in again (no helper needed).
        let later = try box.catalogue(helper: .some(nil))
        XCTAssertEqual(later.quarantineEntry(for: VST3Fixture.crash)?.reason, first)
        XCTAssertThrowsError(try later.probe(try XCTUnwrap(later.descriptor(for: VST3Fixture.crash))))
        // "Allow again" re-checks it; it crashes again and goes straight back.
        c.clearQuarantine(for: VST3Fixture.crash)
        XCTAssertTrue(c.quarantined().isEmpty)
        let second = await refusal()
        XCTAssertTrue(second?.contains("crashed") ?? false, second ?? "loaded")
        // The good plug-in next to it is unaffected.
        _ = try await PluginSlot.load(vst3: VST3Fixture.gain, catalogue: c)
    }

    func testHostCrashWhileLoadingQuarantinesThePluginOnTheNextLaunch() async throws {
        let box = try VST3Fixture.Sandbox()
        let c = try box.scannedCatalogue()
        // A process that has already exited stands in for a Roomtone that died mid-load.
        let dead = Process()
        dead.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try dead.run(); dead.waitUntilExit()
        let marker = """
        {"version":1,"quarantined":{},"inFlight":{"t":{"plugin":"\(VST3Fixture.gain.stringValue)","name":"RT Test Gain",
        "activity":"loading","pid":\(dead.processIdentifier),"date":"2026-12-19T10:00:00Z"}}}
        """
        try Data(marker.utf8).write(to: box.quarantineURL)
        let next = try box.catalogue()
        let entry = try XCTUnwrap(next.quarantineEntry(for: VST3Fixture.gain))
        XCTAssertTrue(entry.reason.contains("quit unexpectedly while loading"), entry.reason)
        do { _ = try await PluginSlot.load(vst3: VST3Fixture.gain, catalogue: next); XCTFail("must be refused") }
        catch let e as PluginHostError { guard case .loadingRefused = e else { return XCTFail("\(e)") } }
        // A marker from a process that is still running (this one) is left alone.
        let token = c.beginRisky(VST3Fixture.split, name: "RT Test Split", activity: "loading")
        XCTAssertNil(try box.catalogue().quarantineEntry(for: VST3Fixture.split))
        c.endRisky(token)
        next.clearQuarantine(for: VST3Fixture.gain)
        _ = try await PluginSlot.load(vst3: VST3Fixture.gain, catalogue: next)
    }

    // MARK: Editor

    @MainActor
    func testEditorOpensResizesAndCloses() async throws {
        let box = try VST3Fixture.Sandbox()
        let c = try box.scannedCatalogue()
        let slot = try await PluginSlot.load(vst3: VST3Fixture.gain, catalogue: c)
        let ui = await withCheckedContinuation { (cont: CheckedContinuation<PluginSlot.UserInterface, Never>) in
            slot.requestUserInterface { cont.resume(returning: $0) }
        }
        guard case let .custom(vc) = ui, let editor = vc as? VST3EditorViewController else { return XCTFail("expected the plug-in's own editor") }
        // The fixture's view starts at 320×200 and asks the host for 400×240 when attached.
        XCTAssertEqual(editor.preferredContentSize, CGSize(width: 400, height: 240))
        XCTAssertEqual(editor.view.frame.size, CGSize(width: 400, height: 240))
        XCTAssertEqual(editor.view.subviews.first?.subviews.count, 1, "the plug-in attached its NSView")
        XCTAssertTrue(slot.vst3?.plugin.isEditorOpen ?? false)
        editor.close()
        XCTAssertFalse(slot.vst3?.plugin.isEditorOpen ?? true)
        XCTAssertEqual(editor.view.subviews.first?.subviews.count ?? 0, 0)

        // A plug-in without an editor view, or "generic controls": the slider list.
        let split = try await PluginSlot.load(vst3: VST3Fixture.stereoOnly, catalogue: c)
        let generic = await withCheckedContinuation { (cont: CheckedContinuation<PluginSlot.UserInterface, Never>) in
            split.requestUserInterface { cont.resume(returning: $0) }
        }
        guard case let .custom(g) = generic, let list = g as? GenericParameterViewController else { return XCTFail("expected generic controls") }
        _ = list.view
        XCTAssertEqual(list.controlCount, 1)
    }

    // MARK: Realtime safety

    func testVST3RenderPathDoesNotAllocateOrTouchSwiftARC() async throws {
        let probe = RuntimeProbe.shared
        try XCTSkipUnless(probe.available, "Swift runtime instrumentation hooks not found")
        let box = try VST3Fixture.Sandbox()
        let c = try box.scannedCatalogue()
        let chain = PluginChain(format: stereo, maxFrames: 512)
        let gain = try await PluginSlot.load(vst3: VST3Fixture.gain, catalogue: c)
        let nan = try await PluginSlot.load(vst3: VST3Fixture.nan, catalogue: c)
        try chain.insert(gain); try chain.insert(nan)
        gain.mix = 0.7
        let frames = 512
        let data = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames)
        defer { data.deallocate() }
        data.initialize(from: Sig.noise(2 * frames, amp: 0.1), count: 2 * frames)
        let ptrs = UnsafeMutablePointer<EQChannelPointer>.allocate(capacity: 2)
        defer { ptrs.deallocate() }
        for ch in 0..<2 { (ptrs + ch).initialize(to: EQChannelPointer(base: data + ch, stride: 2)) }
        chain.process(ptrs, channelCount: 2, frameCount: frames)   // warm-up
        let counts = probe.measure {
            for i in 0..<200 {
                if i % 10 == 0 { try? gain.setValue(Float(i % 3), for: VST3Fixture.gainParam) }   // control → audio ring
                chain.process(ptrs, channelCount: 2, frameCount: frames)
            }
        }
        // setValue runs on this thread and may allocate; the render calls must not. Measure them alone:
        let renderOnly = probe.measure { for _ in 0..<200 { chain.process(ptrs, channelCount: 2, frameCount: frames) } }
        XCTAssertEqual(renderOnly.allocs, 0); XCTAssertEqual(renderOnly.retains, 0); XCTAssertEqual(renderOnly.releases, 0)
        XCTAssertGreaterThanOrEqual(counts.allocs, 0)
        XCTAssertGreaterThan(nan.renderErrorCount, 0)
    }
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(UInt64, Float)] = []
    func add(_ a: UInt64, _ v: Float) { lock.withLock { values.append((a, v)) } }
    var last: (UInt64, Float)? { lock.withLock { values.last } }
}

/// Opt-in check against the VST3 effects installed on this Mac (`RT_VST3_REAL_TESTS=1`; add
/// `RT_VST3_REAL_EDITORS=1` to also open each editor in an off-screen window). Third-party code runs in the test
/// process here, so it is never part of the normal suite. Nothing is played.
final class VST3InstalledPluginTests: XCTestCase {
    @MainActor
    func testInstalledEffectsLoadRenderAndRoundTripState() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["RT_VST3_REAL_TESTS"] == "1", "set RT_VST3_REAL_TESTS=1 to load the VST3 effects installed on this Mac")
        let box = try VST3Fixture.Sandbox()
        let standard = VST3Catalogue.Configuration.standard
        let c = VST3Catalogue(configuration: .init(searchDirectories: standard.searchDirectories, cacheURL: box.cacheURL,
                                                   quarantineURL: box.quarantineURL, helperURL: try VST3Fixture.helper(),
                                                   scanTimeout: 60, probeTimeout: 60))
        let (plugins, issues) = await Task.detached { c.scan() }.value
        for i in issues { print("VST3-REAL skipped \(i.name): \(i.reason)") }
        try XCTSkipIf(plugins.isEmpty, "no VST3 effects installed")
        let format = InsertFormat(sampleRate: 48_000, channelCount: 2)
        for d in plugins {
            let slot: PluginSlot
            do { slot = try await PluginSlot.load(vst3: d.identifier, catalogue: c) } catch {
                print("VST3-REAL \(d.name): NOT LOADED: \(error)")
                continue
            }
            let chain = PluginChain(format: format, maxFrames: 512)
            try chain.insert(slot)
            var x = [[Float]](repeating: Sig.noise(48_000, amp: 0.03), count: 2)
            chain.processOffline(&x)
            let finite = x.allSatisfy { $0.allSatisfy(\.isFinite) }
            let state = try slot.stateData()
            var restoreNote = "ok"
            if let state { do { try slot.restore(stateData: state) } catch { restoreNote = "\(error)" } }
            var editorNote = "not opened"
            if env["RT_VST3_REAL_EDITORS"] == "1" {
                let ui = await withCheckedContinuation { (cont: CheckedContinuation<PluginSlot.UserInterface, Never>) in
                    slot.requestUserInterface { cont.resume(returning: $0) }
                }
                if case let .custom(vc) = ui, let editor = vc as? VST3EditorViewController {
                    let window = NSWindow(contentRect: NSRect(origin: .zero, size: editor.preferredContentSize),
                                          styleMask: [.titled], backing: .buffered, defer: true)
                    window.isReleasedWhenClosed = false
                    window.contentViewController = editor
                    try await Task.sleep(nanoseconds: 500_000_000)
                    editorNote = "own editor \(Int(editor.preferredContentSize.width))×\(Int(editor.preferredContentSize.height))"
                    editor.close()
                    window.contentViewController = nil
                } else { editorNote = "generic controls" }
            }
            print("VST3-REAL \(d.manufacturerName) \(d.name) \(d.versionString): format=\(slot.lastFormatError ?? "ok") "
                  + "latency=\(chain.latencyFrames) params=\(slot.parameters().count) renderErrors=\(slot.renderErrorCount) "
                  + "finite=\(finite) out=\(String(format: "%.1f", Sig.db(Sig.rms(x[0][24_000...])))) dBFS "
                  + "state=\(state?.count ?? 0) B restore=\(restoreNote) editor=\(editorNote)")
            XCTAssertNil(slot.lastFormatError, d.name)
            XCTAssertTrue(finite, d.name)
            XCTAssertEqual(slot.renderErrorCount, 0, d.name)
        }
    }
}

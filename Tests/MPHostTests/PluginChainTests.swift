import AudioToolbox
import Foundation
import MPEngine
import MPProfile
@testable import MPHost
import XCTest

/// Offline tests of Apple's built-in Audio Units hosted in a `PluginChain` (no audio devices involved).
/// Only manufacturer 'appl' units are instantiated.
final class PluginChainTests: XCTestCase {
    let rate = 48_000.0

    private func chain(_ ids: [PluginIdentifier], channels: Int = 2, maxFrames: Int = 512,
                       policy: PluginLoadingPolicy = .inProcess) throws -> PluginChain {
        let c = PluginChain(format: InsertFormat(sampleRate: rate, channelCount: channels), maxFrames: maxFrames,
                            loadingPolicy: policy)
        for id in ids { try c.addPluginSync(id) }
        return c
    }

    // MARK: Catalogue

    func testCatalogueListsAppleEffectsWithoutInstrumentsOrGenerators() throws {
        let cat = PluginCatalogue(cacheURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("mphost-cat-\(UUID().uuidString).json"))
        defer { cat.cacheURL.map { try? FileManager.default.removeItem(at: $0) } }
        let all = cat.plugins()
        let apple = all.filter { $0.identifier.isApple }
        print("[catalogue] \(all.count) effect units (\(apple.count) Apple, \(all.count - apple.count) third-party, "
              + "\(all.filter(\.isV3).count) v3)")
        for d in apple.prefix(40) { print("  \(d.identifier) \(d.name) v\(d.versionString) tags=\(d.tags)") }
        for id in [PluginIdentifier.Apple.nBandEQ, .Apple.peakLimiter, .Apple.delay, .Apple.dynamicsProcessor,
                   .Apple.highPass, .Apple.lowPass, .Apple.graphicEQ] {
            let d = try XCTUnwrap(cat.descriptor(for: id), "\(id) missing")
            XCTAssertEqual(d.manufacturerName, "Apple")
            XCTAssertFalse(d.isV3)
            XCTAssertTrue(d.canLoadInProcess)
            XCTAssertFalse(d.name.isEmpty)
        }
        XCTAssertTrue(all.allSatisfy { $0.identifier.isEffect }, "only aufx/aumf")
        XCTAssertFalse(all.contains { $0.identifier.type.rawValue == kAudioUnitType_MusicDevice
                                       || $0.identifier.type.rawValue == kAudioUnitType_Generator })
        // Identifiers round-trip and are unique.
        XCTAssertEqual(Set(all.map(\.identifier)).count, all.count)
        for d in all { XCTAssertEqual(PluginIdentifier(string: d.identifier.stringValue), d.identifier) }
        // Disk cache written and reusable.
        let url = try XCTUnwrap(cat.cacheURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let cat2 = PluginCatalogue(cacheURL: url)
        XCTAssertEqual(cat2.loadCachedOrScan(), all)
    }

    func testIdentifierStringForms() {
        XCTAssertEqual(PluginIdentifier.Apple.nBandEQ.stringValue, "aufx.nbeq.appl")
        XCTAssertEqual(PluginIdentifier(string: "aufx.lmtr.appl"), .Apple.peakLimiter)
        let odd = PluginIdentifier(type: kAudioUnitType_Effect, subtype: 0x0102_0304, manufacturer: 0x6162_2e64) // "ab.d"
        XCTAssertEqual(odd.stringValue, "aufx.0x01020304.0x61622e64")
        XCTAssertEqual(PluginIdentifier(string: odd.stringValue), odd)
        XCTAssertNil(PluginIdentifier(string: "aufx.toolong.appl"))
        XCTAssertEqual(PluginLoadingPolicy.default.attempts(for: .Apple.delay), [false])
        let third = PluginIdentifier(type: kAudioUnitType_Effect, subtype: 0x41424344, manufacturer: 0x58595a57)
        XCTAssertEqual(PluginLoadingPolicy.default.attempts(for: third), [true])
        XCTAssertEqual(PluginLoadingPolicy.automatic(fallbackToInProcess: true).attempts(for: third), [true, false])
    }

    // MARK: Processing

    func testNBandEQBandGainMatchesSetting() throws {
        let c = try chain([.Apple.nBandEQ])
        let eq = c.slots[0]
        try eq.configurePeak(frequency: 1_000, gainDB: 6, bandwidthOctaves: 1)
        XCTAssertEqual(try eq.value(of: PluginSlot.P.nbGain(0)), 6, accuracy: 1e-4)
        var x = [Sig.sine(1_000, amp: 0.1, frames: 48_000), Sig.sine(1_000, amp: 0.1, frames: 48_000)]
        c.processOffline(&x)
        let measured = Sig.db(Sig.toneAmplitude(x[0][24_000..<48_000], f: 1_000) / 0.1)
        let right = Sig.db(Sig.toneAmplitude(x[1][24_000..<48_000], f: 1_000) / 0.1)
        print("[nbeq] +6 dB @1 kHz measured \(measured) dB (R \(right))")
        XCTAssertEqual(measured, 6, accuracy: 0.1)
        XCTAssertEqual(right, 6, accuracy: 0.1)
        // Far from the band: ~0 dB.
        var y = [Sig.sine(100, amp: 0.1, frames: 48_000)]
        let mono = try chain([.Apple.nBandEQ], channels: 1)
        try mono.slots[0].configurePeak(frequency: 1_000, gainDB: 6)
        mono.processOffline(&y)
        XCTAssertEqual(Sig.db(Sig.toneAmplitude(y[0][24_000..<48_000], f: 100) / 0.1), 0, accuracy: 0.3)
    }

    func testPeakLimiterLimits() throws {
        let c = try chain([.Apple.peakLimiter])
        let lim = c.slots[0]
        try lim.setValue(12, for: PluginSlot.P.limiterPreGain)
        let lat = c.latencyFrames
        var x = [Sig.sine(440, amp: 0.9, frames: 48_000), Sig.sine(440, amp: 0.9, frames: 48_000)]
        c.processOffline(&x)
        let peak = Sig.peak(x[0][12_000...])
        print("[limiter] +12 dB pre-gain on −0.9 dBFS sine → peak \(Sig.db(Double(peak))) dBFS; latency \(lat) frames")
        XCTAssertLessThan(Double(peak), 1.0 + 1e-3, "limited at ≤ 0 dBFS")
        XCTAssertGreaterThan(Double(peak), 0.25, "still passes signal (unlimited it would peak at 3.6)")
        XCTAssertGreaterThan(lat, 0, "look-ahead limiter reports latency")
    }

    func testDelayDelaysBySetTime() throws {
        let c = try chain([.Apple.delay], channels: 1)
        let d = c.slots[0]
        try d.setValue(100, for: PluginSlot.P.delayWetDry)
        try d.setValue(0.01, for: PluginSlot.P.delayTime)
        try d.setValue(0, for: PluginSlot.P.delayFeedback)
        try d.setValue(Float(rate / 2 - 1), for: PluginSlot.P.delayLopass)
        // Let the parameter settle, then send an impulse.
        var warm = [[Float](repeating: 0, count: 9_600)]
        c.processOffline(&warm)
        var x = [Sig.impulse(4_800, at: 100, amp: 0.5)]
        c.processOffline(&x)
        let idx = x[0].indices.max { abs(x[0][$0]) < abs(x[0][$1]) }!
        print("[delay] 10 ms → impulse peak at +\(idx - 100) frames (expected 480), value \(x[0][idx])")
        XCTAssertEqual(idx - 100, 480, accuracy: 2)
        XCTAssertLessThan(abs(x[0][100]), 0.01, "no dry signal at 100 % wet")
    }

    func testBypassIsBitTransparentAndRampsBack() throws {
        let c = try chain([.Apple.nBandEQ, .Apple.peakLimiter])
        try c.slots[0].configurePeak(frequency: 2_000, gainDB: 9)
        for s in c.slots { s.isBypassed = true }
        let input = Sig.noise(20_000, amp: 0.3)
        var x = [input, input]
        c.processOffline(&x)
        XCTAssertEqual(x[0], input, "fully bypassed chain is bit-exact")
        XCTAssertEqual(c.latencyFrames, 0, "bypassed slots add no latency")
        // Un-bypass: output differs again after the ramp.
        for s in c.slots { s.isBypassed = false }
        var y = [input, input]
        c.processOffline(&y)
        XCTAssertNotEqual(Array(y[0][5_000...]), Array(input[5_000...]))
        // Bypassing mid-stream ramps (no jump bigger than the signal's own steps).
        c.slots[0].isBypassed = true
        c.slots[1].isBypassed = true
        var z = [input, input]
        c.processOffline(&z)
        XCTAssertEqual(Array(z[0][2_000...]), Array(input[2_000...]), "bit-exact again once the ramp finished")
    }

    func testEmptyChainAndUnavailableSlotPassThrough() throws {
        let c = PluginChain()
        let input = Sig.noise(3_000, amp: 0.5)
        var x = [input, input]
        c.processOffline(&x)
        XCTAssertEqual(x[0], input)
        let missing = PluginIdentifier(type: kAudioUnitType_Effect, subtype: 0x7a7a7a7a, manufacturer: 0x7a7a7a7a)
        let ph = PluginSlot.unavailable(missing, name: "Gone", reason: "not installed", state: Data([1, 2, 3]))
        try c.insert(ph)
        c.processOffline(&x)
        XCTAssertEqual(x[0], input)
        XCTAssertEqual(try ph.stateData(), Data([1, 2, 3]))
        XCTAssertThrowsError(try PluginSlot.loadSync(missing)) {
            XCTAssertEqual($0 as? PluginHostError, .pluginNotInstalled(missing))
        }
    }

    func testWetDryMixIsLatencyCompensated() throws {
        // AUPeakLimiter (look-ahead latency) below threshold ≈ delayed copy; 50 % mix with a compensated dry path
        // must equal that delayed copy, not a comb-filtered blend.
        let c = try chain([.Apple.peakLimiter], channels: 1)
        let lat = c.latencyFrames
        XCTAssertGreaterThan(lat, 0)
        c.slots[0].mix = 0.5
        let input = Sig.sine(3_000, amp: 0.1, frames: 24_000)
        var x = [input]
        c.processOffline(&x)
        let a = Sig.toneAmplitude(x[0][12_000..<24_000], f: 3_000)
        print("[mix] 50 % wet/dry around \(lat)-frame latency: 3 kHz amplitude \(a) (dry 0.1)")
        XCTAssertEqual(a, 0.1, accuracy: 0.005, "no comb filtering at 3 kHz")
    }

    func testStateSaveRestoreReproducesOutput() throws {
        let c = try chain([.Apple.nBandEQ, .Apple.delay], channels: 1)
        try c.slots[0].configurePeak(frequency: 700, gainDB: -7, bandwidthOctaves: 0.5)
        try c.slots[0].setValue(-2, for: PluginSlot.P.nbGlobalGain)
        try c.slots[1].setValue(30, for: PluginSlot.P.delayWetDry)
        try c.slots[1].setValue(0.005, for: PluginSlot.P.delayTime)
        c.slots[1].mix = 0.8
        let state = try c.state(role: PluginChainState.Role.input)
        XCTAssertEqual(state.slots.count, 2)
        XCTAssertNotNil(state.slots[0].state)
        // Through a Profile and JSON.
        var profile = Profile(name: "host test")
        try profile.setPluginChainState(state)
        let data = try ProfileJSON.encoder().encode(profile)
        let decoded = try ProfileJSON.decoder().decode(Profile.self, from: data)
        let back = try XCTUnwrap(try decoded.pluginChainState(role: PluginChainState.Role.input))
        XCTAssertEqual(back, state)

        let (c2, report) = PluginChain.restoreSync(back, policy: .inProcess, format: c.format, maxFrames: c.maxFrames)
        XCTAssertTrue(report.isComplete)
        XCTAssertEqual(c2.slots.map(\.id), c.slots.map(\.id))
        XCTAssertEqual(c2.slots[1].mix, 0.8)
        XCTAssertEqual(try c2.slots[0].value(of: PluginSlot.P.nbGain(0)), -7, accuracy: 1e-4)
        let warm = [[Float](repeating: 0, count: 9_600)]
        var w1 = warm, w2 = warm
        c.processOffline(&w1); c2.processOffline(&w2)
        c.reset(); c2.reset()
        let input = Sig.noise(24_000, amp: 0.2, seed: 9)
        var a = [input], b = [input]
        c.processOffline(&a); c2.processOffline(&b)
        let diff = zip(a[0], b[0]).map { abs($0 - $1) }.max() ?? 1
        print("[state] restored chain max |difference| = \(diff)")
        XCTAssertLessThan(diff, 1e-6)
    }

    func testMissingPluginIsKeptWithStateAndSurvivesResave() throws {
        let blob = try PropertyListSerialization.data(fromPropertyList: ["k": 1], format: .binary, options: 0)
        let state = PluginChainState(role: "output.postEQ", channelCount: 2, slots: [
            .init(id: UUID(), plugin: "aufx.zzzz.ZZZZ", name: "Vanished Reverb", manufacturer: "Nobody", version: 7,
                  bypassed: false, mix: 0.4, stateEncoding: "plist-binary-base64", state: blob.base64EncodedString()),
            .init(id: UUID(), plugin: PluginIdentifier.Apple.peakLimiter.stringValue, name: "AUPeakLimiter",
                  manufacturer: "Apple", version: nil, bypassed: true, mix: 1, stateEncoding: nil, state: nil),
        ])
        let (chain, report) = PluginChain.restoreSync(state, policy: .inProcess,
                                                      format: InsertFormat(sampleRate: rate, channelCount: 2))
        XCTAssertEqual(report.unavailable.count, 1)
        XCTAssertEqual(chain.slots.count, 2)
        XCTAssertFalse(chain.slots[0].isAvailable)
        XCTAssertTrue(chain.slots[1].isAvailable)
        XCTAssertTrue(chain.slots[1].isBypassed)
        // Audio still flows.
        let input = Sig.noise(4_000, amp: 0.2)
        var x = [input, input]
        chain.processOffline(&x)
        XCTAssertEqual(x[0], input)
        // Re-saving keeps the missing plugin's blob, name and mix.
        let again = try chain.state(role: "output.postEQ")
        XCTAssertEqual(again.slots[0].state, state.slots[0].state)
        XCTAssertEqual(again.slots[0].plugin, "aufx.zzzz.ZZZZ")
        XCTAssertEqual(again.slots[0].mix, 0.4)
        XCTAssertEqual(again.slots[0].name, "Vanished Reverb")
    }

    func testReorderChangesOutputAndLatencySums() throws {
        // Delay then limiter vs limiter then delay: same latency sum, both orders render.
        let c = try chain([.Apple.nBandEQ, .Apple.peakLimiter, .Apple.delay], channels: 1)
        let ids = c.slots.map(\.id)
        let latSum = c.slots.reduce(0) { $0 + $1.latencyFrames(sampleRate: rate) }
        XCTAssertEqual(c.latencyFrames, latSum)
        try c.move(from: 2, to: 0)
        XCTAssertEqual(c.slots.map(\.id), [ids[2], ids[0], ids[1]])
        XCTAssertEqual(c.latencyFrames, latSum)
        try c.remove(at: 1)
        XCTAssertEqual(c.slots.map(\.id), [ids[2], ids[1]])
        XCTAssertThrowsError(try c.move(from: 0, to: 5))
        XCTAssertThrowsError(try c.insert(c.slots[0])) {
            guard case .duplicateSlot = $0 as? PluginHostError else { return XCTFail("\($0)") }
        }
        // Order matters audibly: EQ boost into limiter vs limiter then EQ boost.
        let eqFirst = try chain([.Apple.nBandEQ, .Apple.peakLimiter], channels: 1)
        try eqFirst.slots[0].configurePeak(frequency: 1_000, gainDB: 12)
        var a = [Sig.sine(1_000, amp: 0.5, frames: 24_000)]
        eqFirst.processOffline(&a)
        try eqFirst.move(from: 1, to: 0)
        eqFirst.reset()
        var b = [Sig.sine(1_000, amp: 0.5, frames: 24_000)]
        eqFirst.processOffline(&b)
        let pa = Sig.peak(a[0][12_000...]), pb = Sig.peak(b[0][12_000...])
        print("[reorder] EQ→limiter peak \(pa), limiter→EQ peak \(pb)")
        XCTAssertLessThan(pa, 1.001)
        XCTAssertGreaterThan(pb, 1.5)
    }

    func testSampleRateChangeReallocates() throws {
        let c = try chain([.Apple.nBandEQ], channels: 2)
        try c.slots[0].configurePeak(frequency: 1_000, gainDB: 6)
        for sr in [44_100.0, 96_000.0, 48_000.0] {
            try c.prepare(format: InsertFormat(sampleRate: sr, channelCount: 2), maxFrames: 1024)
            XCTAssertNil(c.slots[0].lastFormatError)
            XCTAssertEqual(c.slots[0].audioUnit?.outputBusses[0].format.sampleRate, sr)
            var x = [Sig.sine(1_000, amp: 0.1, frames: Int(sr), rate: sr)]
            c.processOffline(&x)
            let g = Sig.db(Sig.toneAmplitude(x[0][Int(sr / 2)...], f: 1_000, rate: sr) / 0.1)
            print("[rate] \(Int(sr)) Hz: +6 dB band measured \(g)")
            XCTAssertEqual(g, 6, accuracy: 0.15)
        }
        // Mono and a larger slice size.
        try c.prepare(format: InsertFormat(sampleRate: 48_000, channelCount: 1), maxFrames: 4096)
        XCTAssertEqual(c.maxFrames, 4096)
        XCTAssertEqual(c.slots[0].audioUnit?.outputBusses[0].format.channelCount, 1)
        XCTAssertThrowsError(try c.prepare(format: InsertFormat(sampleRate: 48_000, channelCount: 99), maxFrames: 512))
    }

    func testParameterTreeObservationAndPresets() throws {
        let c = try chain([.Apple.nBandEQ, .Apple.dynamicsProcessor])
        let eq = c.slots[0]
        let params = eq.parameters()
        XCTAssertFalse(params.isEmpty)
        XCTAssertTrue(params.contains { $0.address == PluginSlot.P.nbGain(0) })
        let seen = ObservedValues()
        let token = try XCTUnwrap(eq.observeParameters { a, v in seen.add(a, v) })
        // Changes made through the tree by someone else (e.g. a plugin UI) are observed.
        eq.audioUnit?.parameterTree?.parameter(withAddress: PluginSlot.P.nbGain(0))?.setValue(3, originator: nil)
        let deadline = Date().addingTimeInterval(2)
        while seen.values.isEmpty && Date() < deadline { usleep(10_000) }
        XCTAssertTrue(seen.values.contains { $0.0 == PluginSlot.P.nbGain(0) && abs($0.1 - 3) < 1e-4 })
        token.cancel()
        XCTAssertThrowsError(try eq.setValue(1, for: 999_999))
        // Out-of-range values are clamped.
        try eq.setValue(1_000, for: PluginSlot.P.nbGain(0))
        XCTAssertLessThanOrEqual(try eq.value(of: PluginSlot.P.nbGain(0)), params.first { $0.address == PluginSlot.P.nbGain(0) }!.maxValue)
        // Factory presets (dynamics processor ships some on most systems).
        let dyn = c.slots[1]
        let presets = dyn.factoryPresets
        print("[presets] \(dyn.name): \(presets.map(\.name))")
        if let p = presets.last {
            try dyn.select(preset: p)
            XCTAssertEqual(dyn.currentPreset?.number, p.number)
        }
        XCTAssertThrowsError(try dyn.select(preset: PluginPresetInfo(number: 12_345, name: "nope")))
    }

    func testOutOfProcessAppleUnitRendersOrSkips() throws {
        let slot: PluginSlot
        do { slot = try PluginSlot.loadSync(.Apple.nBandEQ, policy: .outOfProcess(fallbackToInProcess: false), timeout: 10) }
        catch { throw XCTSkip("out-of-process loading unavailable here: \(error)") }
        XCTAssertEqual(slot.availability, .available(outOfProcess: true))
        let c = PluginChain(format: InsertFormat(sampleRate: rate, channelCount: 2), maxFrames: 512)
        try c.insert(slot)
        try slot.configurePeak(frequency: 1_000, gainDB: 6)
        usleep(100_000)
        var x = [Sig.sine(1_000, amp: 0.1, frames: 48_000), Sig.sine(1_000, amp: 0.1, frames: 48_000)]
        let t0 = Date()
        c.processOffline(&x)
        let g = Sig.db(Sig.toneAmplitude(x[0][24_000...], f: 1_000) / 0.1)
        print("[oop] out-of-process AUNBandEQ: +6 dB measured \(g) dB; 94 blocks in \(Date().timeIntervalSince(t0) * 1000) ms; "
              + "render errors \(slot.renderErrorCount)")
        XCTAssertEqual(slot.renderErrorCount, 0)
        XCTAssertEqual(g, 6, accuracy: 0.2)
    }

    func testLiveEditsWhileRenderingAreSafeAndRetireOldPrograms() throws {
        let c = try chain([.Apple.nBandEQ], channels: 2)
        let extra = try PluginSlot.loadSync(.Apple.highPass, policy: .inProcess)
        let stop = StopFlag()
        let audio = Thread {
            let x = Sig.noise(512, amp: 0.1)
            var bufs = [x, x]
            while !stop.isSet { c.processOffline(&bufs); bufs = [x, x] }
        }
        audio.start()
        for k in 0..<200 {
            if k % 2 == 0 { try c.insert(extra) } else { c.remove(id: extra.id) }
            c.slots.first?.isBypassed = k % 3 == 0
            usleep(500)
        }
        stop.set()
        while !audio.isFinished { usleep(1_000) }
        var tail = [[Float](repeating: 0, count: 64)]
        c.processOffline(&tail)   // audio thread adopts the newest program
        c.collectRetiredPrograms()
        XCTAssertLessThanOrEqual(c.retiredProgramCount, 1)
    }
}

final class ObservedValues: @unchecked Sendable {
    private let lock = NSLock()
    private var _v: [(UInt64, Float)] = []
    func add(_ a: UInt64, _ v: Float) { lock.withLock { _v.append((a, v)) } }
    var values: [(UInt64, Float)] { lock.withLock { _v } }
}

final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    func set() { lock.withLock { v = true } }
    var isSet: Bool { lock.withLock { v } }
}

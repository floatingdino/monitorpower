import AudioToolbox
import Foundation
import MPAudio
import MPEngine
import MPProfile
@testable import MPHost
import XCTest

/// Per-input realtime effects (T27): grouping, persistence, offline render through the renderer's real IO body,
/// realtime-safety probe, session diffing/safety with fake engines, and one live run on the Wing simulator.
final class InputFXTests: XCTestCase {
    let rate = 48_000.0

    // MARK: Grouping

    func testGroupingValidation() {
        let a = InputStrip(layout: .mono(channel: 0))
        let b = InputStrip(layout: .stereo(left: 2, right: 3))
        XCTAssertEqual(InputStripGrouping.validate([a, b], channelCount: 4), [])
        XCTAssertEqual(InputStripGrouping.unusedChannels([a, b], channelCount: 4), [1])

        let dup = InputStrip(layout: .stereo(left: 0, right: 1))
        XCTAssertEqual(InputStripGrouping.validate([a, dup], channelCount: 4), [.channelUsedTwice(channel: 0, strips: [a.id, dup.id])])

        let far = InputStrip(layout: .mono(channel: 8))
        XCTAssertEqual(InputStripGrouping.validate([far], channelCount: 8), [.channelOutOfRange(strip: far.id, channel: 8, available: 8)])
        let neg = InputStrip(layout: .stereo(left: -1, right: 0))
        XCTAssertTrue(InputStripGrouping.validate([neg], channelCount: 2).contains(.channelOutOfRange(strip: neg.id, channel: -1, available: 2)))

        let same = InputStrip(layout: .stereo(left: 1, right: 1))
        XCTAssertEqual(InputStripGrouping.validate([same], channelCount: 2), [.stereoNeedsTwoChannels(strip: same.id)])

        var twin = a; twin.layout = .mono(channel: 1)
        XCTAssertEqual(InputStripGrouping.validate([a, twin], channelCount: 2), [.duplicateStripID(a.id)])

        let badRoute = InputStripRoute(destination: .monitor(deviceUID: "x", channels: [0, 0]))
        let r = InputStrip(layout: .mono(channel: 0), routes: [badRoute])
        XCTAssertEqual(InputStripGrouping.validate([r], channelCount: 1), [.invalidRouteChannels(strip: r.id, route: badRoute.id)])
        XCTAssertTrue(InputStripGrouping.validate([a], channelCount: 1).isEmpty)
    }

    func testPresetsAndNextFreeLayout() {
        XCTAssertEqual(InputStripGrouping.layouts(.allMono, channelCount: 8), (0..<8).map { .mono(channel: $0) })
        XCTAssertEqual(InputStripGrouping.layouts(.stereoPairs, channelCount: 8),
                       [.stereo(left: 0, right: 1), .stereo(left: 2, right: 3), .stereo(left: 4, right: 5), .stereo(left: 6, right: 7)])
        XCTAssertEqual(InputStripGrouping.layouts(.stereoPairs, channelCount: 5).last, .mono(channel: 4))
        for preset in InputStripGrouping.Preset.allCases {
            for n in [1, 2, 5, 8] {
                let s = InputStripGrouping.apply(preset, to: [], channelCount: n)
                XCTAssertEqual(InputStripGrouping.validate(s, channelCount: n), [], "\(preset) \(n)")
                XCTAssertEqual(InputStripGrouping.unusedChannels(s, channelCount: n), [], "every input used")
            }
        }
        // A preset keeps strips whose layout survives (chain, levels, routes) and copies routes to the new ones.
        let route = InputStripRoute(destination: .monitor(deviceUID: "phones", channels: [0, 1]), levelDB: -3)
        let keep = InputStrip(name: "Vocal", layout: .mono(channel: 0), gainDB: 6, routes: [route])
        let regrouped = InputStripGrouping.apply(.allMono, to: [keep, InputStrip(layout: .stereo(left: 2, right: 3))], channelCount: 4)
        XCTAssertEqual(regrouped.count, 4)
        XCTAssertEqual(regrouped[0], keep)
        XCTAssertEqual(regrouped[3].routes.map(\.destination), [route.destination])
        XCTAssertEqual(regrouped[3].routes.first?.levelDB, -3)
        XCTAssertNotEqual(regrouped[3].routes.first?.id, route.id, "copied routes get their own ids")

        let used = [InputStrip(layout: .mono(channel: 0)), InputStrip(layout: .mono(channel: 2))]
        XCTAssertEqual(InputStripGrouping.nextFreeLayout(stereo: false, in: used, channelCount: 5), .mono(channel: 1))
        XCTAssertEqual(InputStripGrouping.nextFreeLayout(stereo: true, in: used, channelCount: 5), .stereo(left: 3, right: 4))
        XCTAssertEqual(InputStripGrouping.nextFreeLayout(stereo: true, in: used, channelCount: 4), .stereo(left: 1, right: 3))
        XCTAssertNil(InputStripGrouping.nextFreeLayout(stereo: true, in: used, channelCount: 3))
        XCTAssertEqual(InputStripLayout.stereo(left: 0, right: 1).displayName, "In 1–2")
        XCTAssertEqual(InputStripLayout.mono(channel: 6).displayName, "In 7")
    }

    // MARK: Persistence

    func testPersistenceRoundTrip() throws {
        // A real chain state (AUNBandEQ with a band set) so the blob is the genuine `fullState` plist.
        let chain = PluginChain(format: InsertFormat(sampleRate: rate, channelCount: 1), maxFrames: 512, loadingPolicy: .inProcess)
        try chain.addPluginSync(.Apple.nBandEQ).configurePeak(frequency: 2_000, gainDB: -4.5)
        chain.slots[0].mix = 0.8
        let strip = InputStrip(name: "Vocal mic", layout: .mono(channel: 1), chain: try chain.state(role: "input.strip.x"),
                               gainDB: 12, muted: true, pan: -0.25, fxBypassed: true,
                               routes: [InputStripRoute(destination: .monitor(deviceUID: "dev.phones", channels: [2, 3]), levelDB: -6),
                                        InputStripRoute(destination: .sidetone(deviceUID: "dev.phones", channels: [2, 3]), enabled: false),
                                        InputStripRoute(destination: .processedMic)])
        let keys = InputStrip(layout: .stereo(left: 2, right: 3))
        var doc = InputStripsDocument()
        doc[deviceUID: "dev.in"] = InputDeviceStrips(deviceUID: "dev.in", deviceName: "Interface", channelCount: 4,
                                                    strips: [strip, keys], ioBufferFrames: 64, enabled: true)
        doc[deviceUID: "dev.other"] = InputDeviceStrips(deviceUID: "dev.other", deviceName: "USB mic", channelCount: 1)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("t27-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = InputStripStore(directory: dir)
        XCTAssertEqual(try store.load(), InputStripsDocument(), "missing file = empty document")
        try store.save(doc)
        let back = try store.load()
        XCTAssertEqual(back, doc)
        XCTAssertEqual(back[deviceUID: "dev.in"]?.strips[0].chain?.slots.first?.stateData, strip.chain?.slots.first?.stateData)
        XCTAssertEqual(store.url.lastPathComponent, "input-strips.json")

        // The restored chain state renders like the original (state survived the file).
        let (restored, report) = PluginChain.restoreSync(back[deviceUID: "dev.in"]!.strips[0].chain!,
                                                          format: InsertFormat(sampleRate: rate, channelCount: 1), maxFrames: 512)
        XCTAssertTrue(report.isComplete)
        try chain.prepare(format: InsertFormat(sampleRate: rate, channelCount: 1), maxFrames: 512)
        var a = [Sig.noise(8_192, amp: 0.2)], b = a
        chain.processOffline(&a); restored.processOffline(&b)
        XCTAssertEqual(zip(a[0], b[0]).map { abs($0 - $1) }.max() ?? 1, 0, accuracy: 1e-6)

        // Remove a device; tolerant decoding of a minimal hand-written file.
        try store.update { $0[deviceUID: "dev.other"] = nil }
        XCTAssertEqual(try store.load().devices.map(\.deviceUID), ["dev.in"])
        let minimal = #"{"devices":[{"deviceUID":"u","strips":[{"layout":{"stereo":{"left":0,"right":1}}}]}]}"#
        let m = try JSONDecoder().decode(InputStripsDocument.self, from: Data(minimal.utf8))
        XCTAssertEqual(m.devices[0].strips[0].name, "In 1–2")
        XCTAssertEqual(m.devices[0].ioBufferFrames, 64)
        XCTAssertEqual(m.devices[0].strips[0].routes, [])
        XCTAssertEqual(m.schemaVersion, InputStripsDocument.currentSchemaVersion)

        // Schema 1 saved the old 128-frame default (no UI sets it): migrated to 64; other values and schema-2 files kept.
        func decode(_ json: String) throws -> InputStripsDocument { try JSONDecoder().decode(InputStripsDocument.self, from: Data(json.utf8)) }
        let v1 = try decode(#"{"schemaVersion":1,"devices":[{"deviceUID":"a","ioBufferFrames":128},{"deviceUID":"b","ioBufferFrames":256}]}"#)
        XCTAssertEqual(v1.devices.map(\.ioBufferFrames), [64, 256])
        XCTAssertEqual(v1.schemaVersion, 2)
        XCTAssertEqual(try decode(#"{"schemaVersion":2,"devices":[{"deviceUID":"a","ioBufferFrames":128}]}"#).devices[0].ioBufferFrames, 128)
    }

    // MARK: Offline render

    private func gainChain(_ db: Float, width: Int) throws -> PluginChain {
        let c = PluginChain(format: InsertFormat(sampleRate: rate, channelCount: width), maxFrames: InputFXRenderer.sliceFrames,
                            loadingPolicy: .inProcess)
        try c.addPluginSync(.Apple.nBandEQ).setValue(db, for: PluginSlot.P.nbGlobalGain)
        return c
    }

    private func amp(_ x: [Float], _ f: Double) -> Double { Sig.toneAmplitude(x[24_000..<48_000], f: f) }

    func testEachStripRunsItsOwnChainAndMixesToDestinations() throws {
        // Inputs: ch0 1 kHz (mono strip A, −12 dB chain), ch1 1 kHz (mono strip C, no chain, muted),
        //         ch2 1 kHz / ch3 2 kHz (stereo strip B, +6 dB chain).
        let a = InputStripProcessor(stripID: UUID(), layout: .mono(channel: 0), chain: try gainChain(-12, width: 1),
                                    sends: [.init(routeID: UUID(), outputChannels: [0, 1], appliesPan: true),
                                            .init(routeID: UUID(), outputChannels: [4, 5], appliesPan: false)],
                                    pan: -1)
        let b = InputStripProcessor(stripID: UUID(), layout: .stereo(left: 2, right: 3), chain: try gainChain(6, width: 2),
                                    sends: [.init(routeID: UUID(), outputChannels: [0, 1], appliesPan: true)])
        let c = InputStripProcessor(stripID: UUID(), layout: .mono(channel: 1),
                                    sends: [.init(routeID: UUID(), outputChannels: [0, 1], appliesPan: true)], muted: true)
        let r = InputFXRenderer(sampleRate: rate)
        for p in [a, b, c] { try p.prepare(sampleRate: rate) }
        XCTAssertEqual(a.chainMode, .mono, "AUNBandEQ accepts mono: a true mono chain")
        XCTAssertEqual(b.chainMode, .stereo)
        XCTAssertEqual(c.chainMode, .none)
        r.setStrips([a, b, c])
        let tone1 = Sig.sine(1_000, amp: 0.1, frames: 48_000), tone2 = Sig.sine(2_000, amp: 0.1, frames: 48_000)
        let input = [tone1, tone1, tone1, tone2]
        var out = r.renderOffline(input: input, outputChannels: 6)
        let gA = 0.1 * pow(10, -12.0 / 20), gB = 0.1 * pow(10, 6.0 / 20)
        // Monitor pair: A hard left (cos 0 = 1), B balanced centre (unity), C muted.
        XCTAssertEqual(amp(out[0], 1_000), gA + gB, accuracy: 2e-3, "L = A(−12) + B.L(+6), in phase")
        XCTAssertEqual(amp(out[1], 1_000), 0, accuracy: 1e-4, "A panned hard left, C muted, B.R has no 1 kHz")
        XCTAssertEqual(amp(out[1], 2_000), gB, accuracy: 2e-3, "B.R through B's own chain only")
        XCTAssertEqual(amp(out[0], 2_000), 0, accuracy: 1e-4)
        // Second destination (sidetone-style, no pan): only A, unity to both channels.
        XCTAssertEqual(amp(out[4], 1_000), gA, accuracy: 1e-3)
        XCTAssertEqual(amp(out[5], 1_000), gA, accuracy: 1e-3)
        XCTAssertEqual(Double(Sig.peak(out[2][...])), 0, "unrouted outputs are silence")
        XCTAssertEqual(Double(Sig.peak(out[3][...])), 0)
        // Strip meters: A post-chain, C pre-mute (still shows its input while muted).
        XCTAssertEqual(a.meters.read()[0].peakDB, Sig.db(gA), accuracy: 0.2)
        XCTAssertEqual(c.meters.read()[0].peakDB, Sig.db(0.1), accuracy: 0.2)
        XCTAssertEqual(r.busMeters(outputChannels: [4, 5])?.read()[1].peakDB ?? -200, Sig.db(gA), accuracy: 0.2)
        print(String(format: "[input-fx] L 1k %.4f (exp %.4f), R 2k %.4f (exp %.4f), side 1k %.4f (exp %.4f)",
                     amp(out[0], 1_000), gA + gB, amp(out[1], 2_000), gB, amp(out[4], 1_000), gA))

        // Live controls: centre pan (−3 dB each side), unmute C, bypass A's chain, −6 dB send level on A's second route.
        a.pan = 0; c.isMuted = false; a.isFXBypassed = true
        a.setSendLevel(routeID: a.sends[1].routeID, db: -6)
        out = r.renderOffline(input: input, outputChannels: 6)
        let k = cos(Double.pi / 4)
        XCTAssertEqual(amp(out[1], 1_000), 0.1 * k + 0.1 * k, accuracy: 2e-3, "R = A(bypassed, centre) + C(centre)")
        XCTAssertEqual(amp(out[4], 1_000), 0.1 * pow(10, -6.0 / 20), accuracy: 1e-3, "bypassed chain → dry × send level")
        XCTAssertEqual(a.latencyFrames, 0)

        // Regroup live: drop B, A becomes the only strip on the monitor pair.
        r.setStrips([a])
        out = r.renderOffline(input: input, outputChannels: 6)
        XCTAssertEqual(amp(out[1], 2_000), 0, accuracy: 1e-4, "removed strip no longer mixed")
        r.collectRetiredPrograms()
        XCTAssertLessThanOrEqual(r.retiredProgramCount, 1)

        // Master mute ramps every bus to exact silence.
        r.isMuted = true
        out = r.renderOffline(input: input, outputChannels: 6)
        XCTAssertEqual(out[0].suffix(1_000).map(abs).max(), 0)
    }

    func testStereoStripToMonoBusAndBalance() throws {
        let p = InputStripProcessor(stripID: UUID(), layout: .stereo(left: 0, right: 1),
                                    sends: [.init(routeID: UUID(), outputChannels: [0], appliesPan: true),
                                            .init(routeID: UUID(), outputChannels: [1, 2], appliesPan: true)], pan: 0.5)
        try p.prepare(sampleRate: rate)
        let r = InputFXRenderer(sampleRate: rate)
        r.setStrips([p])
        let out = r.renderOffline(input: [Sig.sine(1_000, amp: 0.2, frames: 48_000), Sig.sine(1_000, amp: 0.1, frames: 48_000)],
                                  outputChannels: 3)
        XCTAssertEqual(amp(out[0], 1_000), 0.15, accuracy: 1e-3, "stereo → mono bus = (L + R)/2")
        XCTAssertEqual(amp(out[1], 1_000), 0.2 * 0.5, accuracy: 1e-3, "balance +0.5: L × 0.5")
        XCTAssertEqual(amp(out[2], 1_000), 0.1, accuracy: 1e-3, "R unity")
    }

    func testChainWidthRule() throws {
        XCTAssertEqual(InputStripProcessor.chainWidth(stripWidth: 1, monoRejected: false), 1)
        XCTAssertEqual(InputStripProcessor.chainWidth(stripWidth: 1, monoRejected: true), 2)
        XCTAssertEqual(InputStripProcessor.chainWidth(stripWidth: 2, monoRejected: false), 2)
        XCTAssertEqual(InputStripProcessor.chainWidth(stripWidth: 2, monoRejected: true), 2)
        // A real unit: AUMatrixReverb, if it refuses 1 → 1 the mono strip must fall back to dual mono and still render.
        let reverb = PluginIdentifier(type: kAudioUnitType_Effect, subtype: kAudioUnitSubType_MatrixReverb, manufacturer: kAudioUnitManufacturer_Apple)
        guard let slot = try? PluginSlot.loadSync(reverb, policy: .inProcess) else { throw XCTSkip("AUMatrixReverb not available") }
        let chain = PluginChain(format: InsertFormat(sampleRate: rate, channelCount: 1), maxFrames: InputFXRenderer.sliceFrames, loadingPolicy: .inProcess)
        try chain.insert(slot)
        let p = InputStripProcessor(stripID: UUID(), layout: .mono(channel: 0), chain: chain,
                                    sends: [.init(routeID: UUID(), outputChannels: [0], appliesPan: false)])
        try p.prepare(sampleRate: rate)
        print("[input-fx] mono strip with AUMatrixReverb: chain mode \(p.chainMode.rawValue), format error at width \(chain.format.channelCount): \(slot.lastFormatError ?? "none")")
        XCTAssertNil(slot.lastFormatError, "the chosen width is accepted")
        XCTAssertEqual(p.chainMode == .dualMono, chain.format.channelCount == 2)
        let r = InputFXRenderer(sampleRate: rate)
        r.setStrips([p])
        let out = r.renderOffline(input: [Sig.impulse(24_000, at: 100, amp: 0.5)], outputChannels: 1)
        XCTAssertGreaterThan(Sig.rms(out[0][2_000...]), 1e-5, "reverb tail rendered on the mono strip")
        XCTAssertEqual(slot.renderErrorCount, 0)
    }

    // MARK: Realtime safety

    func testRendererBodyIsRealtimeSafeDuringLiveEdits() throws {
        let probe = RuntimeProbe.shared
        try XCTSkipUnless(probe.available, "Swift runtime instrumentation hooks not found")
        let a = InputStripProcessor(stripID: UUID(), layout: .mono(channel: 0), chain: try gainChain(-6, width: 1),
                                    sends: [.init(routeID: UUID(), outputChannels: [0, 1], appliesPan: true)])
        let b = InputStripProcessor(stripID: UUID(), layout: .stereo(left: 1, right: 2), chain: try gainChain(3, width: 2),
                                    sends: [.init(routeID: UUID(), outputChannels: [0, 1], appliesPan: true),
                                            .init(routeID: UUID(), outputChannels: [2], appliesPan: false)])
        for p in [a, b] { try p.prepare(sampleRate: rate) }
        let r = InputFXRenderer(sampleRate: rate)
        r.setStrips([a, b])
        let body = r.makeBlock()
        let frames = 256
        let inData = UnsafeMutablePointer<Float>.allocate(capacity: 4 * frames), outData = UnsafeMutablePointer<Float>.allocate(capacity: 4 * frames)
        defer { inData.deallocate(); outData.deallocate() }
        let noise = Sig.noise(4 * frames, amp: 0.1)
        inData.initialize(from: noise, count: 4 * frames)
        var inABL = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 4, mDataByteSize: UInt32(16 * frames), mData: inData))
        var outABL = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 4, mDataByteSize: UInt32(16 * frames), mData: outData))
        var tin = AudioTimeStamp(); tin.mFlags = .sampleTimeValid; tin.mSampleTime = 0
        var tout = AudioTimeStamp(); tout.mFlags = .sampleTimeValid; tout.mSampleTime = 384
        for _ in 0..<20 { body(&inABL, &tin, &outABL, &tout) }
        let stop = StopFlag()
        let control = Thread {
            var k = 0
            while !stop.isSet {
                a.pan = Double(k % 5) / 2 - 1
                a.isMuted = k % 7 == 3
                b.isFXBypassed = k % 3 == 1
                b.gainDB = Double(-(k % 9))
                b.setSendLevel(routeID: b.sends[1].routeID, db: Double(-(k % 4)), enabled: k % 6 != 5)
                b.chain?.slots.first?.isBypassed = k % 4 == 2
                r.setStrips(k % 2 == 0 ? [a] : [a, b])     // lock-free program swaps
                k += 1
                usleep(400)
            }
        }
        control.start()
        let counts = probe.measure {
            for _ in 0..<2_000 { body(&inABL, &tin, &outABL, &tout) }
        }
        stop.set()
        while !control.isFinished { usleep(1_000) }
        let build = HostTestEnv.isOptimized ? "release" : "debug"
        print("[rt-safety] input-fx body ×2000 (2 strips, chains, live edits + program swaps): swift allocs \(counts.allocs), "
              + "retains \(counts.retains), releases \(counts.releases) (\(build)); cycles \(r.stats.pointee.cycles)")
        XCTAssertEqual(counts.allocs, 0)
        if HostTestEnv.isOptimized {
            XCTAssertEqual(counts.retains, 0)
            XCTAssertEqual(counts.releases, 0)
        } else {
            XCTAssertEqual(counts.retains, counts.releases)
        }
        XCTAssertEqual(r.stats.pointee.ioDelta, 384)
        XCTAssertEqual((a.chain?.slots ?? []).reduce(0) { $0 + $1.renderErrorCount }, 0)
    }

    // MARK: Session (fake engines: no I/O)

    final class FakeEngine: InputFXEngineControlling {
        let configuration: InputFXEngine.Configuration
        var outputDeviceUID: String { configuration.outputDeviceUID }
        private(set) var strips: [InputStripProcessor] = []
        private(set) var starts = 0
        private(set) var stops = 0
        var isMuted = false
        init(_ c: InputFXEngine.Configuration) { configuration = c }
        func start() throws { starts += 1 }
        func stop() { stops += 1 }
        func setStrips(_ p: [InputStripProcessor]) throws {
            for x in p where x.preparedSampleRate != 48_000 { try x.prepare(sampleRate: 48_000) }
            strips = p
        }
        var state: InputFXEngine.State { stops < starts ? .running : .idle }
        var status: InputFXEngine.Status { .init(state: state, sampleRate: 48_000, bufferFrames: 128, ioDeltaFrames: 256,
                                                 inputDeviceFrames: 10, outputDeviceFrames: 20) }
        func busMeters(outputChannels: [Int]) -> LevelMeters? { nil }
    }

    private func sessionEnv(_ made: @escaping (FakeEngine) -> Void) -> InputFXSession.Environment {
        let devices: [String: OutputDeviceTraits] = [
            "phones": OutputDeviceTraits(uid: "phones", name: "Desk Headphone Amp", transport: .usb, dataSourceName: "Headphones"),
            "iface": OutputDeviceTraits(uid: "iface", name: "Scarlett 2i4", transport: .usb),
            "builtin": OutputDeviceTraits(uid: "builtin", name: "MacBook Pro Speakers", transport: .builtIn, dataSourceName: "Internal Speakers"),
            MonitorPowerVirtualDevice.micFeedUID: OutputDeviceTraits(uid: MonitorPowerVirtualDevice.micFeedUID, name: "MonitorPower Mic Feed", transport: .virtual),
        ]
        return InputFXSession.Environment(traits: { devices[$0] }, makeEngine: { cfg, _ in let e = FakeEngine(cfg); made(e); return e },
                                          loadSlot: { id, _, sid in try PluginSlot.loadSync(id, policy: .inProcess, slotID: sid) })
    }

    func testSessionGroupsByDeviceAppliesSafetyAndDiffs() throws {
        var engines: [FakeEngine] = []
        let s = InputFXSession(inputDeviceUID: "in", options: .init(allowPhysicalOutput: true, loadingPolicy: .inProcess),
                               environment: sessionEnv { engines.append($0) })
        let eqState = PluginChainState(role: "input.strip", slots: [
            PluginChainState.Slot(id: UUID(), plugin: PluginIdentifier.Apple.nBandEQ.stringValue, name: "AUNBandEQ", manufacturer: "Apple",
                                  version: nil, bypassed: false, mix: 1, stateEncoding: nil, state: nil)])
        var vocal = InputStrip(name: "Vocal", layout: .mono(channel: 0), chain: eqState, routes: [
            InputStripRoute(destination: .monitor(deviceUID: "phones", channels: [0, 1])),
            InputStripRoute(destination: .processedMic)])
        let keys = InputStrip(name: "Keys", layout: .stereo(left: 2, right: 3), routes: [
            InputStripRoute(destination: .monitor(deviceUID: "phones", channels: [0, 1]))])
        var cfg = InputDeviceStrips(deviceUID: "in", deviceName: "Interface", channelCount: 4, strips: [vocal, keys])
        XCTAssertEqual(s.apply(cfg), [])
        XCTAssertEqual(s.activeDeviceUIDs, [MonitorPowerVirtualDevice.micFeedUID, "phones"].sorted())
        let phones = try XCTUnwrap(engines.first { $0.outputDeviceUID == "phones" })
        let feed = try XCTUnwrap(engines.first { $0.outputDeviceUID == MonitorPowerVirtualDevice.micFeedUID })
        XCTAssertEqual(phones.strips.map(\.stripID), [vocal.id, keys.id])
        XCTAssertEqual(feed.strips.map(\.stripID), [vocal.id])
        XCTAssertEqual(s.processors(stripID: vocal.id).count, 2, "one chain instance per destination device")
        XCTAssertFalse(s.processors(stripID: vocal.id)[0].chain === s.processors(stripID: vocal.id)[1].chain)
        XCTAssertEqual(phones.configuration.ioBufferFrames, 64)
        XCTAssertNotNil(phones.configuration.outputPolicy, "loudspeaker policy re-checked by the engine on device events")
        let lat = s.latency(stripID: vocal.id)
        XCTAssertEqual(lat.count, 2)
        XCTAssertEqual(lat.first { $0.deviceUID == "phones" }?.totalFrames, 256 + 30)

        // Live control change: same processors, values applied.
        let before = s.processors(stripID: vocal.id)
        vocal.gainDB = -9; vocal.muted = true; vocal.pan = 0.3
        cfg.strips[0] = vocal
        XCTAssertEqual(s.apply(cfg), [])
        XCTAssertTrue(zip(before, s.processors(stripID: vocal.id)).allSatisfy { $0 === $1 })
        XCTAssertEqual(before[0].gainDB, -9, accuracy: 1e-4)
        XCTAssertTrue(before[1].isMuted)

        // Chain edit in place: add a slot → existing unit object kept, new one loaded, same processor.
        let firstSlot = try XCTUnwrap(before[0].chain?.slots.first)
        vocal.chain?.slots.append(PluginChainState.Slot(id: UUID(), plugin: PluginIdentifier.Apple.peakLimiter.stringValue, name: "AUPeakLimiter",
                                                        manufacturer: "Apple", version: nil, bypassed: true, mix: 1, stateEncoding: nil, state: nil))
        cfg.strips[0] = vocal
        XCTAssertEqual(s.apply(cfg), [])
        XCTAssertTrue(s.processors(stripID: vocal.id)[0] === before[0])
        XCTAssertTrue(before[0].chain?.slots.first === firstSlot, "unchanged unit keeps its DSP state")
        XCTAssertEqual(before[0].chain?.slots.map(\.name), ["AUNBandEQ", "AUPeakLimiter"])
        XCTAssertEqual(before[0].chain?.slots.map(\.isAvailable), [true, true], "real units, not placeholders")
        XCTAssertEqual(before[1].chain?.slots.map(\.isAvailable), [true, true], "the second instance got its own units too")
        XCTAssertFalse(before[0].chain?.slots.last === before[1].chain?.slots.last)
        XCTAssertEqual(before[0].chain?.slots.last?.isBypassed, true)

        // Regroup: mono → stereo pair = new processor; route removed → feed engine stopped.
        vocal.layout = .stereo(left: 0, right: 1)
        vocal.routes.removeLast()
        cfg.strips[0] = vocal
        XCTAssertEqual(s.apply(cfg), [])
        XCTAssertEqual(s.activeDeviceUIDs, ["phones"])
        XCTAssertEqual(feed.stops, 1)
        XCTAssertFalse(s.processors(stripID: vocal.id)[0] === before[0])
        XCTAssertEqual(s.processors(stripID: vocal.id)[0].chainMode, .stereo)

        // Safety: interface without a headphone data source needs confirmation; built-in speakers are refused.
        var guitar = InputStrip(name: "Guitar", layout: .mono(channel: 1), routes: [
            InputStripRoute(destination: .monitor(deviceUID: "iface", channels: [0, 1])),
            InputStripRoute(destination: .sidetone(deviceUID: "builtin", channels: [0, 1]))])
        cfg.strips = [vocal, guitar]
        let issues = s.apply(cfg)
        XCTAssertEqual(issues.count, 2)
        guard case .needsConfirmation(let t)? = issues.first(where: { $0.deviceUID == "iface" })?.kind else { return XCTFail("\(issues)") }
        XCTAssertEqual(issues.first { $0.deviceUID == "builtin" }?.kind, .refused)
        XCTAssertFalse(s.activeDeviceUIDs.contains("iface"), "nothing opened before the confirmation")
        XCTAssertFalse(s.activeDeviceUIDs.contains("builtin"))
        s.setOptions(.init(allowPhysicalOutput: true, policy: LoudspeakerPolicy(confirmedHeadphones: [.init(t)]), loadingPolicy: .inProcess))
        guitar.routes.removeLast()
        cfg.strips[1] = guitar
        XCTAssertEqual(s.apply(cfg), [])
        XCTAssertTrue(s.activeDeviceUIDs.contains("iface"))

        // Without allowPhysicalOutput, physical outputs are refused outright; the virtual feed is fine.
        let strict = InputFXSession(inputDeviceUID: "in", options: .init(), environment: sessionEnv { _ in })
        let strictIssues = strict.apply(InputDeviceStrips(deviceUID: "in", deviceName: "x", channelCount: 4, strips: [
            InputStrip(layout: .mono(channel: 0), routes: [InputStripRoute(destination: .monitor(deviceUID: "phones", channels: [0])),
                                                           InputStripRoute(destination: .processedMic)])]))
        XCTAssertEqual(strictIssues.map(\.kind), [.refused])
        XCTAssertEqual(strict.activeDeviceUIDs, [MonitorPowerVirtualDevice.micFeedUID])
        // Missing destination device.
        let missing = strict.apply(InputDeviceStrips(deviceUID: "in", deviceName: "x", channelCount: 4, strips: [
            InputStrip(layout: .mono(channel: 0), routes: [InputStripRoute(destination: .monitor(deviceUID: "gone", channels: [0]))])]))
        XCTAssertEqual(missing.map(\.kind), [.missingDevice])
        strict.stop(); s.stop()
        XCTAssertFalse(s.isRunning)
        XCTAssertTrue(engines.allSatisfy { $0.stops >= 1 })
    }

    // MARK: Engine validation and one live run (Wing simulator only)

    func testEngineRefusesPhysicalOutputWithoutOpeningIt() throws {
        guard let physical = try AudioDevice.outputs().first(where: { !$0.isVirtual && !$0.isAggregate && !$0.isHidden }) else {
            throw XCTSkip("no physical output")
        }
        let p = InputStripProcessor(stripID: UUID(), layout: .mono(channel: 0), sends: [.init(routeID: UUID(), outputChannels: [0], appliesPan: false)])
        let e = InputFXEngine(configuration: .init(inputDeviceUID: HostTestEnv.wing()?.uid ?? physical.uid, outputDeviceUID: physical.uid),
                              strips: [p])
        XCTAssertThrowsError(try e.start()) { err in
            guard case .outputRefused(let uid, _) = err as? PassthroughError else { return XCTFail("\(err)") }
            XCTAssertEqual(uid, physical.uid)
        }
        XCTAssertEqual(e.status.cycles, 0)
        if case .failed = e.state {} else { XCTFail("state \(e.state)") }
    }

    func testEngineOnWingRunsStripChainToItsRoute() throws {
        guard let wing = HostTestEnv.wing() else { throw XCTSkip("Wing Simulator not installed") }
        let wrate = wing.nominalSampleRate
        // Wing in 0 → mono strip (AUNBandEQ global −6 dB) → Wing out 1 (loops to Wing in 1).
        let chain = PluginChain(format: InsertFormat(sampleRate: wrate, channelCount: 1), maxFrames: InputFXRenderer.sliceFrames, loadingPolicy: .inProcess)
        try chain.addPluginSync(.Apple.nBandEQ).setValue(-6, for: PluginSlot.P.nbGlobalGain)
        let p = InputStripProcessor(stripID: UUID(), layout: .mono(channel: 0), chain: chain,
                                    sends: [.init(routeID: UUID(), outputChannels: [1], appliesPan: false)])
        let e = InputFXEngine(configuration: .init(inputDeviceUID: wing.uid, outputDeviceUID: wing.uid, ioBufferFrames: 128), strips: [p])
        try e.start()
        defer { e.stop() }
        XCTAssertEqual(e.state, .running)
        usleep(200_000)
        let n = Int(wrate)
        var sig = [Float](repeating: 0, count: n)
        for i in Int(0.2 * wrate)..<Int(0.8 * wrate) { sig[i] = Float(sin(2 * Double.pi * 1_000 * Double(i) / wrate)) }
        let rec = try PlayRecordSession(.init(outputDeviceUID: wing.uid, outputChannels: [0], inputDeviceUID: wing.uid,
                                              inputChannels: [0, 1], sampleRate: wrate, maxOutputGainDB: -20, tailSeconds: 0.2)).run(signal: sig)
        let direct = rec.recording[0], through = rec.recording[1]
        if Sig.peak(direct[...]) == 0 { throw XCTSkip("silent input: Microphone permission likely missing for the test process") }
        let w = Int(0.4 * wrate)..<Int(0.7 * wrate)
        let gain = Sig.db(Sig.toneAmplitude(through[w], f: 1_000, rate: wrate) / Sig.toneAmplitude(direct[w], f: 1_000, rate: wrate))
        let st = e.status
        print(String(format: "[input-fx live] Wing in0 → strip(−6 dB) → out1: %.3f dB; ioDelta %d, load %.4f, late %d",
                     gain, st.ioDeltaFrames, st.callbackLoad, st.lateCycles))
        XCTAssertEqual(gain, -6, accuracy: 0.1)
        XCTAssertGreaterThan(st.cycles, 10)
        XCTAssertEqual(p.meters.read()[0].peakDB, Sig.db(0.1 * 0.5), accuracy: 1.5, "strip meter saw the post-chain signal")
    }
}

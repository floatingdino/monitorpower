import CoreAudio
@_spi(Testing) import MPEngine
import MPCore
import MPProfile
import XCTest

/// T25: several stereo pairs of one output device rendered in one IO cycle, each with its own EQ.
final class T25PairRenderTests: XCTestCase {
    /// Hand-built buffer lists: input = device inputs (ignored) + 2-ch tap, output = one interleaved `outChannels` buffer.
    final class Buffers {
        let frames: Int, outChannels: Int
        let inABL = AudioBufferList.allocate(maximumBuffers: 2)
        let outABL = AudioBufferList.allocate(maximumBuffers: 1)
        let devIn: UnsafeMutablePointer<Float>
        let tap: UnsafeMutablePointer<Float>
        let out: UnsafeMutablePointer<Float>
        init(frames: Int, outChannels: Int) {
            self.frames = frames; self.outChannels = outChannels
            devIn = .allocate(capacity: 2 * frames); devIn.initialize(repeating: 9, count: 2 * frames)
            tap = .allocate(capacity: 2 * frames); tap.initialize(repeating: 0, count: 2 * frames)
            out = .allocate(capacity: outChannels * frames); out.initialize(repeating: 0, count: outChannels * frames)
            inABL[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * frames), mData: devIn)
            inABL[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * frames), mData: tap)
            outABL[0] = AudioBuffer(mNumberChannels: UInt32(outChannels), mDataByteSize: UInt32(4 * outChannels * frames), mData: out)
        }
        deinit {
            free(inABL.unsafeMutablePointer); free(outABL.unsafeMutablePointer)
            devIn.deallocate(); tap.deallocate(); out.deallocate()
        }
        func channel(_ c: Int) -> [Float] { (0..<frames).map { out[$0 * outChannels + c] } }
    }

    /// An impulse on the stereo tap comes out of every pair through that pair's own EQ: each channel's transfer
    /// function equals its pair's analytic cascade (max error < 0.01 dB), and the pairs differ from one another.
    func testEachPairGetsItsOwnResponse() throws {
        let frames = 16_384, rate = 48_000.0, amp: Float = 0.05
        let main = EQRenderer()
        try main.setEQ(StereoEQ(linked: TestProfiles.speakers), immediate: true)
        let phones = EQRenderer(configuration: .init(maxChannels: 2))
        try phones.setEQ(StereoEQ(linked: TestProfiles.headphonesRight), immediate: true)
        let third = EQRenderer(configuration: .init(maxChannels: 2))
        try third.setEQ(StereoEQ(left: TestProfiles.tenBand, right: TestProfiles.bandLimit), immediate: true)
        let b = Buffers(frames: frames, outChannels: 6)
        b.tap[0] = amp; b.tap[1] = amp

        let status = CorrectionEngine.simulateIOCycle(renderer: main, outputChannels: [0, 1], sampleRate: rate,
                                                      input: b.inABL.unsafePointer, output: b.outABL.unsafeMutablePointer,
                                                      frameCount: frames, tapFirstChannel: 2, tapChannelCount: 2,
                                                      additionalPairs: [(phones, [2, 3]), (third, [4, 5])])
        let expected: [EQSettings] = [TestProfiles.speakers, TestProfiles.speakers, TestProfiles.headphonesRight,
                                      TestProfiles.headphonesRight, TestProfiles.tenBand, TestProfiles.bandLimit]
        var irs: [[Double]] = []
        for c in 0..<6 {
            let ir = b.channel(c).map { Double($0) / Double(amp) }
            irs.append(ir)
            let (err, at) = DSPCheck.maxError(ir: ir, eq: expected[c], sampleRate: rate)
            print("[t25] channel \(c): max error \(err) dB at \(at) Hz")
            XCTAssertLessThan(err, 0.01, "channel \(c) at \(at) Hz")
        }
        // The pairs really are different responses (1 kHz: +6 dB peak on the main pair only).
        let m1k = DSPCheck.magnitudeDB(irs[0], at: 1_000, sampleRate: rate)
        let p1k = DSPCheck.magnitudeDB(irs[2], at: 1_000, sampleRate: rate)
        XCTAssertGreaterThan(abs(m1k - p1k), 3)
        XCTAssertEqual(status.pairs.count, 2)
        XCTAssertGreaterThan(status.pairs[0].peakDBFS, CorrectionEngine.OutputLevel.floorDB)
        // The main pair's meter only covers the main pair's channels.
        XCTAssertEqual(status.outputLevel?.peakDBFS.count, 2)
    }

    /// The single-pair path is bit-identical with and without (disabled) lanes present in the render state.
    func testMainPairUnchangedByAdditionalPairs() throws {
        let frames = 2_048
        func render(withLane: Bool) throws -> [Float] {
            let main = EQRenderer()
            try main.setEQ(StereoEQ(linked: TestProfiles.tenBand), immediate: true)
            let lane = EQRenderer(configuration: .init(maxChannels: 2))
            let b = Buffers(frames: frames, outChannels: 4)
            var rng = Noise(seed: 7)
            for i in 0..<(2 * frames) { b.tap[i] = rng.next() * 0.1 }
            _ = CorrectionEngine.simulateIOCycle(renderer: main, outputChannels: [0, 1], sampleRate: 48_000,
                                                 input: b.inABL.unsafePointer, output: b.outABL.unsafeMutablePointer,
                                                 frameCount: frames, tapFirstChannel: 2, tapChannelCount: 2,
                                                 additionalPairs: withLane ? [(lane, [2, 3])] : [])
            return b.channel(0) + b.channel(1)
        }
        XCTAssertEqual(try render(withLane: false), try render(withLane: true))
    }

    /// Disabling a pair fades it out over 20 ms (no step), then leaves its channels untouched; re-enabling fades in.
    /// The main pair is not affected by either.
    func testPairEnableTogglesFadeWithoutTouchingTheMainPair() throws {
        let frames = 512, rate = 48_000.0
        let main = EQRenderer()
        let lane = EQRenderer(configuration: .init(maxChannels: 2))
        let b = Buffers(frames: frames, outChannels: 4)
        let (keep, body) = CorrectionEngine.makeIOCycleBody(renderer: main, outputChannels: [0, 1], sampleRate: rate,
                                                            tapFirstChannel: 2, tapChannelCount: 2,
                                                            additionalPairs: [(lane, [2, 3])])
        var phase = 0
        func cycle(prefill: Float = 0) -> (main: [Float], pair: [Float]) {
            for i in 0..<frames {
                let v = Float(0.5 * sin(2 * Double.pi * 440 * Double(phase + i) / rate))
                b.tap[2 * i] = v; b.tap[2 * i + 1] = v
            }
            phase += frames
            for i in 0..<(4 * frames) { b.out[i] = prefill }
            body(b.inABL.unsafePointer, b.outABL.unsafeMutablePointer, frames)
            return (b.channel(0), b.channel(2))
        }
        let on = cycle()
        XCTAssertEqual(on.pair, on.main, "flat pair = flat main pair")
        CorrectionEngine.setIOCyclePairEnabled(keep, index: 0, enabled: false)
        var fadeOut: [Float] = []
        var mains: [Float] = []
        for _ in 0..<3 { let c = cycle(); fadeOut += c.pair; mains += c.main }
        let fadeFrames = Int(rate * 0.02)
        // Envelope ratio |pair| / |main| decreases monotonically to 0 within the fade length; no jump > one step.
        var lastRatio: Float = 1, lastIndex = -1
        for i in 0..<fadeFrames where abs(mains[i]) > 0.05 {
            let ratio = fadeOut[i] / mains[i]
            XCTAssertLessThanOrEqual(ratio, lastRatio + 1e-5, "frame \(i)")
            // At most one fade increment per frame since the last checked frame (no step).
            XCTAssertGreaterThanOrEqual(ratio, lastRatio - Float(i - lastIndex) * 1.001 / Float(fadeFrames) - 1e-5, "frame \(i): step")
            lastRatio = ratio; lastIndex = i
        }
        XCTAssertEqual(fadeOut[(fadeFrames + 1)...].map(abs).max() ?? 1, 0, accuracy: 1e-7)
        // Fully off: the pair's channels are left as they were (not written at all).
        let off = cycle(prefill: 0.25)
        XCTAssertTrue(off.pair.allSatisfy { $0 == 0.25 })
        XCTAssertFalse(off.main.allSatisfy { $0 == 0.25 })
        CorrectionEngine.setIOCyclePairEnabled(keep, index: 0, enabled: true)
        let fadeIn = cycle()
        XCTAssertEqual(fadeIn.pair[0], 0, accuracy: 0.01)
        XCTAssertLessThan(abs(fadeIn.pair[frames - 1]), abs(fadeIn.main[frames - 1]) + 1e-6)
        for _ in 0..<2 { _ = cycle() }
        let steady = cycle()
        XCTAssertEqual(steady.pair, steady.main)
        withExtendedLifetime(keep) {}
    }

    /// The IOProc body with two additional pairs, while another thread swaps the pairs' programs and toggles them,
    /// makes no Swift runtime allocation (and, in release, no retain/release) on the audio thread.
    func testIOCycleWithPairsIsRealtimeSafe() throws {
        let probe = RuntimeProbe.shared
        try XCTSkipUnless(probe.available, "Swift runtime instrumentation hooks not found")
        let frames = 512
        let main = EQRenderer()
        try main.setEQ(StereoEQ(linked: TestProfiles.tenBand), immediate: true)
        let l1 = EQRenderer(configuration: .init(maxChannels: 2)), l2 = EQRenderer(configuration: .init(maxChannels: 2))
        try l1.setEQ(StereoEQ(linked: TestProfiles.speakers), immediate: true)
        let b = Buffers(frames: frames, outChannels: 6)
        for i in 0..<(2 * frames) { b.tap[i] = 0.01 }
        let (keep, body) = CorrectionEngine.makeIOCycleBody(renderer: main, outputChannels: [0, 1], sampleRate: 48_000,
                                                            tapFirstChannel: 2, tapChannelCount: 2,
                                                            additionalPairs: [(l1, [2, 3]), (l2, [4, 5])])
        let input = b.inABL.unsafePointer, output = b.outABL.unsafeMutablePointer
        body(input, output, frames)
        let stop = ManagedFlag()
        let controller = Thread {
            var k = 0
            while !stop.isSet {
                k += 1
                try? l2.setEQ(StereoEQ(linked: k % 2 == 0 ? TestProfiles.speakers : TestProfiles.headphonesRight))
                l1.setBypass(k % 3 == 0)
                CorrectionEngine.setIOCyclePairEnabled(keep, index: 1, enabled: k % 2 == 0)
                usleep(300)
            }
        }
        controller.start()
        let counts = probe.measure { for _ in 0..<2_000 { body(input, output, frames) } }
        stop.set()
        while controller.isExecuting { usleep(1_000) }
        withExtendedLifetime(keep) {}
        print("[rt-safety] IOProc body with 2 pairs ×2000 (\(EngineTestEnv.isOptimized ? "release" : "debug")): allocs \(counts.allocs), retains \(counts.retains), releases \(counts.releases)")
        XCTAssertEqual(counts.allocs, 0)
        if EngineTestEnv.isOptimized {
            XCTAssertEqual(counts.retains, 0)
            XCTAssertEqual(counts.releases, 0)
        } else {
            XCTAssertLessThanOrEqual(counts.retains, 4 * 2_000)
        }
    }

    func testPairsAreValidatedAgainstTheDeviceChannelCount() {
        XCTAssertNil(CorrectionEngine.pairProblem([2, 3], deviceOutputChannels: 4, primary: [0, 1]))
        XCTAssertNotNil(CorrectionEngine.pairProblem([4, 5], deviceOutputChannels: 4, primary: [0, 1]))
        XCTAssertNotNil(CorrectionEngine.pairProblem([3, 4], deviceOutputChannels: 4, primary: [0, 1]))
        XCTAssertNotNil(CorrectionEngine.pairProblem([1, 2], deviceOutputChannels: 4, primary: [0, 1]), "overlaps main")
        XCTAssertNotNil(CorrectionEngine.pairProblem([2, 2], deviceOutputChannels: 4, primary: [0, 1]))
        XCTAssertNotNil(CorrectionEngine.pairProblem([2], deviceOutputChannels: 4, primary: [0, 1]))
        XCTAssertNil(CorrectionEngine.pairProblem([0, 1], deviceOutputChannels: 4, primary: [2, 3]))
        XCTAssertEqual(CorrectionEngine.OutputInfo(uid: "u", name: "n", channels: [0, 1]).deviceOutputChannels, 2)
        XCTAssertEqual(CorrectionEngine.OutputInfo(uid: "u", name: "n", channels: [0, 1], deviceOutputChannels: 8).deviceOutputChannels, 8)
    }

    /// Without a running stream, pair settings are stored, applied to their own renderers and reported in status.
    func testSetPairsAppliesProfilesToPairRenderers() throws {
        let engine = CorrectionEngine(configuration: .init(output: .device(uid: "none"), source: .processes(pids: [], deviceUID: nil)))
        let phones = Profile(name: "Phones", kind: .headphones, filters: TestProfiles.headphonesRight.filters, preampDB: -3)
        engine.setPairs([.init(channels: [2, 3], profile: phones), .init(channels: [4, 5], enabled: false, bypassed: true)])
        let s = engine.status
        XCTAssertEqual(s.pairs.map(\.channels), [[2, 3], [4, 5]])
        XCTAssertEqual(s.pairs[0].profileID, phones.id)
        XCTAssertTrue(s.pairs[0].enabled)
        XCTAssertFalse(s.pairs[1].enabled)
        XCTAssertTrue(s.pairs[1].bypassed)
        XCTAssertEqual(engine.pairRenderer(channels: [2, 3])?.activeProfileID, phones.id)
        XCTAssertEqual(engine.pairRenderer(channels: [2, 3])?.configuration.maxChannels, 2)
        engine.bypass = true
        XCTAssertTrue(engine.status.pairs[0].bypassed, "user bypass applies to every pair")
        XCTAssertTrue(engine.pairRenderer(channels: [2, 3])?.isBypassed ?? false)
    }
}

final class ManagedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// ProfileResolver per pair (T25).
final class T25PairResolverTests: XCTestCase {
    private var dir: URL!
    private var store: ProfileStore!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("MPEngineT25-\(UUID().uuidString)")
        store = ProfileStore(directory: dir)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func testResolverResolvesEachPair() throws {
        let monitors = try store.save(Profile(name: "Monitors", filters: TestProfiles.speakers.filters, preampDB: -6))
        let phones = try store.save(Profile(name: "Phones", kind: .headphones, filters: TestProfiles.headphonesRight.filters))
        let fallback = try store.save(Profile(name: "Default"))
        var t = AssignmentTable(defaultProfileID: fallback.id)
        t.assign(monitors.id, to: .uid("scarlett"))
        t.assign(phones.id, to: .uid("scarlett", pair: ChannelPair(2, 3)))
        t.assign(phones.id, to: .uid("scarlett", pair: ChannelPair(4, 5)))
        t.setEnabled(false, for: .uid("scarlett", pair: ChannelPair(4, 5)))
        t.assign(phones.id, to: .uid("scarlett", pair: ChannelPair(8, 9)))
        t.assign(UUID(), to: .uid("scarlett", pair: ChannelPair(6, 7)))
        try store.saveAssignments(t)
        let r = ProfileResolver(store: store)
        let out = ProfileResolver.Output(uid: "scarlett", name: "Scarlett 18i8", dataSource: nil, defaultPair: .front, outputChannels: 8)

        XCTAssertEqual(r.resolve(out).profile?.id, monitors.id)
        let ds = r.resolvePairs(out)
        XCTAssertEqual(ds.map(\.pair), [ChannelPair(2, 3), ChannelPair(4, 5), ChannelPair(6, 7), ChannelPair(8, 9)])
        XCTAssertEqual(ds[0].profile?.id, phones.id)
        XCTAssertTrue(ds[0].enabled)
        XCTAssertNil(ds[0].problem)
        XCTAssertFalse(ds[1].enabled, "disabled rule")
        XCTAssertEqual(ds[1].profile?.id, phones.id)
        XCTAssertTrue(ds[2].enabled, "missing profile plays flat")
        XCTAssertNil(ds[2].profile)
        XCTAssertNotNil(ds[2].problem)
        XCTAssertFalse(ds[2].isInvalidPair)
        XCTAssertFalse(ds[3].enabled, "8–9 is not on an 8-output device")
        XCTAssertTrue(ds[3].isInvalidPair)
        XCTAssertNotNil(ds[3].problem)
        let settings = r.pairSettings(out)
        XCTAssertEqual(settings.map(\.channels), [[2, 3], [4, 5], [6, 7]])
        XCTAssertEqual(settings.map(\.enabled), [true, false, true])
        // A single pair, and the default pair asked explicitly.
        XCTAssertEqual(r.resolve(out, pair: ChannelPair(2, 3)).profile?.id, phones.id)
        XCTAssertEqual(r.resolve(out, pair: .front).profile?.id, monitors.id)
        // A 2-output device of another UID gets none of them.
        XCTAssertTrue(r.resolvePairs(.init(uid: "other", name: "Other", dataSource: nil, outputChannels: 2)).isEmpty)
        // From an engine OutputInfo: default pair and channel count are taken from it.
        let info = CorrectionEngine.OutputInfo(uid: "scarlett", name: "Scarlett 18i8", channels: [0, 1], deviceOutputChannels: 4)
        let fromInfo = r.resolvePairs(ProfileResolver.Output(info))
        XCTAssertEqual(fromInfo.filter { !$0.isInvalidPair }.map(\.pair), [ChannelPair(2, 3)])
    }

    func testResolverApplyPushesPairsToEngine() throws {
        let phones = try store.save(Profile(name: "Phones", kind: .headphones, filters: TestProfiles.headphonesRight.filters))
        var t = AssignmentTable()
        t.assign(phones.id, to: .uid("dev", pair: ChannelPair(2, 3)))
        try store.saveAssignments(t)
        let r = ProfileResolver(store: store)
        let engine = CorrectionEngine(configuration: .init(output: .device(uid: "none"), source: .processes(pids: [], deviceUID: nil)))
        let out = ProfileResolver.Output(uid: "dev", name: "Dev", dataSource: nil, defaultPair: .front, outputChannels: 4)
        try r.apply(for: out, to: engine)
        XCTAssertEqual(engine.status.pairs.map(\.channels), [[2, 3]])
        XCTAssertEqual(engine.status.pairs.first?.profileID, phones.id)
        XCTAssertEqual(r.lastPairDecisions.map(\.pair), [ChannelPair(2, 3)])
    }
}

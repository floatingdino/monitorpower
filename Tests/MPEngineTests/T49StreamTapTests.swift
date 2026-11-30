import CoreAudio
import MPAudio
@_spi(Testing) import MPEngine
import MPCore
import MPProfile
import XCTest

/// T49: device-stream tap (unity gain, the stream's channel layout) mapped onto the output device's channels.
final class T49StreamTapTests: XCTestCase {
    /// Hand-built buffer lists: input = 2 device inputs (ignored) + an interleaved `tapChannels` tap, output = one
    /// interleaved `outChannels` buffer.
    final class Buffers {
        let frames: Int, tapChannels: Int, outChannels: Int
        let inABL = AudioBufferList.allocate(maximumBuffers: 2)
        let outABL = AudioBufferList.allocate(maximumBuffers: 1)
        let devIn: UnsafeMutablePointer<Float>
        let tap: UnsafeMutablePointer<Float>
        let out: UnsafeMutablePointer<Float>
        init(frames: Int, tapChannels: Int, outChannels: Int) {
            self.frames = frames; self.tapChannels = tapChannels; self.outChannels = outChannels
            devIn = .allocate(capacity: 2 * frames); devIn.initialize(repeating: 9, count: 2 * frames)
            tap = .allocate(capacity: tapChannels * frames); tap.initialize(repeating: 0, count: tapChannels * frames)
            out = .allocate(capacity: outChannels * frames); out.initialize(repeating: 0, count: outChannels * frames)
            inABL[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * frames), mData: devIn)
            inABL[1] = AudioBuffer(mNumberChannels: UInt32(tapChannels), mDataByteSize: UInt32(4 * tapChannels * frames), mData: tap)
            outABL[0] = AudioBuffer(mNumberChannels: UInt32(outChannels), mDataByteSize: UInt32(4 * outChannels * frames), mData: out)
        }
        deinit {
            free(inABL.unsafeMutablePointer); free(outABL.unsafeMutablePointer)
            devIn.deallocate(); tap.deallocate(); out.deallocate()
        }
        /// Fills tap channel c with independent noise (distinct per channel).
        func fillNoise(seed: UInt64, amplitude: Float = 0.2) {
            var rng = Noise(seed: seed)
            for i in 0..<(tapChannels * frames) { tap[i] = rng.next() * amplitude }
        }
        func tapChannel(_ c: Int) -> [Float] { (0..<frames).map { tap[$0 * tapChannels + c] } }
        func channel(_ c: Int) -> [Float] { (0..<frames).map { out[$0 * outChannels + c] } }
        var input: UnsafePointer<AudioBufferList> { inABL.unsafePointer }
        var output: UnsafeMutablePointer<AudioBufferList> { outABL.unsafeMutablePointer }
    }

    /// Renders `x` (one stereo pair) through a fresh renderer with `eq`, for reference.
    func reference(_ eq: StereoEQ?, left: [Float], right: [Float]) throws -> [[Float]] {
        let r = EQRenderer(configuration: .init(maxChannels: 2))
        try r.setEQ(eq, immediate: true)
        var bufs = [left, right]
        r.process(&bufs)
        return bufs
    }

    // MARK: Channel mapping

    /// 4-channel tap (Scarlett 2i4 layout), main on outs 1–2 with a flat program: outs 1–2 = tap 0/1 bit-exact (unity),
    /// outs 3–4 (rendered by nobody) = tap 2/3 bit-exact.
    func testFourChannelTapMainUnityAndUntouchedChannelsPassThrough() {
        let b = Buffers(frames: 1_024, tapChannels: 4, outChannels: 4)
        b.fillNoise(seed: 11)
        let s = CorrectionEngine.simulateIOCycle(renderer: EQRenderer(), outputChannels: [0, 1], sampleRate: 48_000,
                                                 input: b.input, output: b.output, frameCount: b.frames,
                                                 tapFirstChannel: 2, tapChannelCount: 4, tapStreamFirstChannel: 0)
        for c in 0..<4 { XCTAssertEqual(b.channel(c), b.tapChannel(c), "out \(c + 1)") }
        XCTAssertEqual(s.outputLevel?.peakDBFS.count, 2, "meter covers the main pair only")
    }

    /// Same, with the main pair on outs 3–4 of the stream: outs 3–4 read tap 2/3, outs 1–2 pass tap 0/1 through.
    func testMainOnSecondPairReadsItsOwnTapChannels() throws {
        let b = Buffers(frames: 1_024, tapChannels: 4, outChannels: 4)
        b.fillNoise(seed: 12)
        let main = EQRenderer()
        try main.setEQ(StereoEQ(linked: TestProfiles.speakers), immediate: true)
        let (keep, body) = CorrectionEngine.makeIOCycleBody(renderer: main, outputChannels: [2, 3], sampleRate: 48_000,
                                                            tapFirstChannel: 2, tapChannelCount: 4, tapStreamFirstChannel: 0)
        body(b.input, b.output, b.frames)
        XCTAssertEqual(CorrectionEngine.ioCyclePassthroughChannels(keep), [0, 1])
        XCTAssertEqual(b.channel(0), b.tapChannel(0))
        XCTAssertEqual(b.channel(1), b.tapChannel(1))
        let ref = try reference(StereoEQ(linked: TestProfiles.speakers), left: b.tapChannel(2), right: b.tapChannel(3))
        XCTAssertEqual(b.channel(2), ref[0])
        XCTAssertEqual(b.channel(3), ref[1])
    }

    /// A stream that starts at device channel 2 (a device with several streams): tap channel k → device channel 2 + k.
    func testStreamOffsetMapsTapChannelsToDeviceChannels() {
        let b = Buffers(frames: 512, tapChannels: 4, outChannels: 6)
        b.fillNoise(seed: 13)
        for i in 0..<(6 * b.frames) { b.out[i] = 0.5 }   // channels the tap does not cover stay as they were
        let (keep, body) = CorrectionEngine.makeIOCycleBody(renderer: EQRenderer(), outputChannels: [2, 3], sampleRate: 48_000,
                                                            tapFirstChannel: 2, tapChannelCount: 4, tapStreamFirstChannel: 2)
        body(b.input, b.output, b.frames)
        XCTAssertEqual(CorrectionEngine.ioCyclePassthroughChannels(keep), [4, 5])
        XCTAssertTrue(b.channel(0).allSatisfy { $0 == 0.5 })
        XCTAssertTrue(b.channel(1).allSatisfy { $0 == 0.5 })
        for k in 0..<4 { XCTAssertEqual(b.channel(2 + k), b.tapChannel(k), "device channel \(2 + k)") }
    }

    /// A pair lane on outs 3–4 with its own input processes tap 2/3 through its own EQ; the main pair is unaffected.
    func testPairLaneProcessesItsOwnChannels() throws {
        let b = Buffers(frames: 2_048, tapChannels: 4, outChannels: 4)
        b.fillNoise(seed: 14)
        let main = EQRenderer()
        try main.setEQ(StereoEQ(linked: TestProfiles.speakers), immediate: true)
        let lane = EQRenderer(configuration: .init(maxChannels: 2))
        try lane.setEQ(StereoEQ(linked: TestProfiles.headphonesRight), immediate: true)
        _ = CorrectionEngine.simulateIOCycle(renderer: main, outputChannels: [0, 1], sampleRate: 48_000,
                                             input: b.input, output: b.output, frameCount: b.frames,
                                             tapFirstChannel: 2, tapChannelCount: 4,
                                             additionalPairs: [(lane, [2, 3])], pairInputs: [.ownChannels],
                                             tapStreamFirstChannel: 0)
        let mainRef = try reference(StereoEQ(linked: TestProfiles.speakers), left: b.tapChannel(0), right: b.tapChannel(1))
        let laneRef = try reference(StereoEQ(linked: TestProfiles.headphonesRight), left: b.tapChannel(2), right: b.tapChannel(3))
        XCTAssertEqual(b.channel(0), mainRef[0]); XCTAssertEqual(b.channel(1), mainRef[1])
        XCTAssertEqual(b.channel(2), laneRef[0]); XCTAssertEqual(b.channel(3), laneRef[1])
    }

    /// `.mainMix` keeps the T25 behaviour on a stream tap: outs 3–4 = the main input through the pair's EQ.
    func testMainMixPairDuplicatesTheMainInput() throws {
        let b = Buffers(frames: 2_048, tapChannels: 4, outChannels: 4)
        b.fillNoise(seed: 15)
        let lane = EQRenderer(configuration: .init(maxChannels: 2))
        try lane.setEQ(StereoEQ(linked: TestProfiles.headphonesRight), immediate: true)
        _ = CorrectionEngine.simulateIOCycle(renderer: EQRenderer(), outputChannels: [0, 1], sampleRate: 48_000,
                                             input: b.input, output: b.output, frameCount: b.frames,
                                             tapFirstChannel: 2, tapChannelCount: 4,
                                             additionalPairs: [(lane, [2, 3])], pairInputs: [.mainMix],
                                             tapStreamFirstChannel: 0)
        let laneRef = try reference(StereoEQ(linked: TestProfiles.headphonesRight), left: b.tapChannel(0), right: b.tapChannel(1))
        XCTAssertEqual(b.channel(2), laneRef[0]); XCTAssertEqual(b.channel(3), laneRef[1])
        XCTAssertEqual(b.channel(0), b.tapChannel(0))
    }

    /// A disabled lane on the stream passes its own tap channels through bit-exact (instead of leaving them silent),
    /// and the enable fade crossfades from them to the rendered pair without a step.
    func testDisabledLanePassesThroughAndEnableCrossfades() throws {
        let frames = 512, rate = 48_000.0
        let b = Buffers(frames: frames, tapChannels: 4, outChannels: 4)
        let lane = EQRenderer(configuration: .init(maxChannels: 2))
        try lane.setEQ(StereoEQ(linked: EQSettings(preampDB: -6, filters: [])), immediate: true)
        let (keep, body) = CorrectionEngine.makeIOCycleBody(renderer: EQRenderer(), outputChannels: [0, 1], sampleRate: rate,
                                                            tapFirstChannel: 2, tapChannelCount: 4,
                                                            additionalPairs: [(lane, [2, 3])], pairInputs: [.ownChannels],
                                                            tapStreamFirstChannel: 0)
        XCTAssertEqual(CorrectionEngine.ioCyclePassthroughChannels(keep), [], "the lane covers 3–4")
        CorrectionEngine.setIOCyclePairEnabled(keep, index: 0, enabled: false)
        var phase = 0
        func cycle() -> [Float] {
            for i in 0..<frames {
                let v = Float(0.5 * sin(2 * Double.pi * 440 * Double(phase + i) / rate))
                for c in 0..<4 { b.tap[4 * i + c] = v }
            }
            phase += frames
            for i in 0..<(4 * frames) { b.out[i] = 0 }
            body(b.input, b.output, frames)
            return b.channel(2)
        }
        // Fade-out from the initial "on" state, then fully off.
        for _ in 0..<3 { _ = cycle() }
        let off = cycle()
        XCTAssertEqual(off, b.tapChannel(2), "off = bit-exact passthrough")
        XCTAssertEqual(b.channel(3), b.tapChannel(3))
        // Fade in: the ratio out/tap goes from 1 (dry) to 0.5 (−6 dB) monotonically.
        CorrectionEngine.setIOCyclePairEnabled(keep, index: 0, enabled: true)
        var ratios: [Float] = []
        for _ in 0..<3 {
            let y = cycle(), x = b.tapChannel(2)
            for i in 0..<frames where abs(x[i]) > 0.1 { ratios.append(y[i] / x[i]) }
        }
        XCTAssertEqual(ratios.first ?? 0, 1, accuracy: 0.01)
        XCTAssertEqual(ratios.last ?? 0, 0.5012, accuracy: 0.001)
        for i in 1..<ratios.count { XCTAssertLessThanOrEqual(ratios[i], ratios[i - 1] + 1e-5) }
        withExtendedLifetime(keep) {}
    }

    /// Switching a lane between own channels and the main mix at runtime (no rebuild).
    func testLaneInputSwitchesAtRuntime() throws {
        let b = Buffers(frames: 256, tapChannels: 4, outChannels: 4)
        b.fillNoise(seed: 16)
        let lane = EQRenderer(configuration: .init(maxChannels: 2))
        let (keep, body) = CorrectionEngine.makeIOCycleBody(renderer: EQRenderer(), outputChannels: [0, 1], sampleRate: 48_000,
                                                            tapFirstChannel: 2, tapChannelCount: 4,
                                                            additionalPairs: [(lane, [2, 3])], pairInputs: [.mainMix],
                                                            tapStreamFirstChannel: 0)
        body(b.input, b.output, b.frames)
        XCTAssertEqual(b.channel(2), b.tapChannel(0))
        CorrectionEngine.setIOCyclePairInput(keep, index: 0, input: .ownChannels)
        body(b.input, b.output, b.frames)
        XCTAssertEqual(b.channel(2), b.tapChannel(2))
        XCTAssertEqual(b.channel(3), b.tapChannel(3))
    }

    /// A stereo device (2-channel stream tap) renders exactly as the unmapped stereo path did.
    func testStereoDeviceUnchanged() throws {
        func render(mapped: Bool) throws -> [Float] {
            let main = EQRenderer()
            try main.setEQ(StereoEQ(linked: TestProfiles.tenBand), immediate: true)
            let b = Buffers(frames: 2_048, tapChannels: 2, outChannels: 2)
            b.fillNoise(seed: 17)
            _ = CorrectionEngine.simulateIOCycle(renderer: main, outputChannels: [0, 1], sampleRate: 48_000,
                                                 input: b.input, output: b.output, frameCount: b.frames,
                                                 tapFirstChannel: 2, tapChannelCount: 2,
                                                 tapStreamFirstChannel: mapped ? 0 : nil)
            return b.channel(0) + b.channel(1)
        }
        XCTAssertEqual(try render(mapped: true), try render(mapped: false))
    }

    /// Mono device: 1-channel stream tap, main = [0] at unity.
    func testMonoDevice() {
        let b = Buffers(frames: 256, tapChannels: 1, outChannels: 1)
        b.fillNoise(seed: 18)
        _ = CorrectionEngine.simulateIOCycle(renderer: EQRenderer(), outputChannels: [0], sampleRate: 48_000,
                                             input: b.input, output: b.output, frameCount: b.frames,
                                             tapFirstChannel: 2, tapChannelCount: 1, tapStreamFirstChannel: 0)
        XCTAssertEqual(b.channel(0), b.tapChannel(0))
    }

    /// The mapped IOProc body (main + an own-input lane + passthrough channels) stays allocation-free.
    func testMappedIOCycleIsRealtimeSafe() throws {
        let probe = RuntimeProbe.shared
        try XCTSkipUnless(probe.available, "Swift runtime instrumentation hooks not found")
        let b = Buffers(frames: 512, tapChannels: 8, outChannels: 8)
        b.fillNoise(seed: 19, amplitude: 0.01)
        let main = EQRenderer()
        try main.setEQ(StereoEQ(linked: TestProfiles.tenBand), immediate: true)
        let lane = EQRenderer(configuration: .init(maxChannels: 2))
        let (keep, body) = CorrectionEngine.makeIOCycleBody(renderer: main, outputChannels: [0, 1], sampleRate: 48_000,
                                                            tapFirstChannel: 2, tapChannelCount: 8,
                                                            additionalPairs: [(lane, [2, 3])], tapStreamFirstChannel: 0)
        XCTAssertEqual(CorrectionEngine.ioCyclePassthroughChannels(keep), [4, 5, 6, 7])
        body(b.input, b.output, b.frames)
        let stop = ManagedFlag()
        let controller = Thread {
            var k = 0
            while !stop.isSet {
                k += 1
                CorrectionEngine.setIOCyclePairEnabled(keep, index: 0, enabled: k % 2 == 0)
                CorrectionEngine.setIOCyclePairInput(keep, index: 0, input: k % 3 == 0 ? .mainMix : .ownChannels)
                usleep(300)
            }
        }
        controller.start()
        let counts = probe.measure { for _ in 0..<2_000 { body(b.input, b.output, b.frames) } }
        stop.set()
        while controller.isExecuting { usleep(1_000) }
        withExtendedLifetime(keep) {}
        print("[rt-safety] mapped IOProc body ×2000 (\(EngineTestEnv.isOptimized ? "release" : "debug")): allocs \(counts.allocs), retains \(counts.retains), releases \(counts.releases)")
        XCTAssertEqual(counts.allocs, 0)
        if EngineTestEnv.isOptimized {
            XCTAssertEqual(counts.retains, 0)
            XCTAssertEqual(counts.releases, 0)
        } else {
            XCTAssertLessThanOrEqual(counts.retains, 4 * 2_000)
        }
    }

    // MARK: Source, plan, status

    func testTapOptionsForStreamSource() throws {
        let o = try CorrectionEngine.tapOptionsForTesting(.outputDeviceStream(mute: .mutedWhenTapped, excludedPIDs: [42]),
                                                          outputDeviceUID: "dev", stream: 1)
        XCTAssertEqual(o.deviceUID, "dev")
        XCTAssertEqual(o.stream, 1)
        XCTAssertNil(o.includedPIDs, "excluding variant (all processes but ours)")
        XCTAssertTrue(o.excludeCurrentProcess)
        XCTAssertEqual(o.excludedPIDs, [42])
        XCTAssertEqual(o.muteBehavior, .mutedWhenTapped)
        XCTAssertFalse(o.mono)
        let d = try CorrectionEngine.tapOptionsForTesting(.outputDeviceStream(mute: .unmuted), outputDeviceUID: "dev")
        XCTAssertEqual(d.stream, 0)
        XCTAssertEqual(CorrectionEngine.TapSource.outputDeviceStream(mute: .unmuted).kind, .outputDeviceStream)
        XCTAssertEqual(CorrectionEngine.TapSource.global(mute: .unmuted).kind, .global)
        XCTAssertEqual(CorrectionEngine.TapSource.processes(pids: [], deviceUID: "x").kind, .processesStream)
        XCTAssertEqual(CorrectionEngine.TapSource.processes(pids: [], deviceUID: nil).kind, .processesMixdown)
        XCTAssertTrue(CorrectionEngine.TapKind.outputDeviceStream.isUnityGain)
        XCTAssertFalse(CorrectionEngine.TapKind.global.isUnityGain)
        XCTAssertFalse(CorrectionEngine.TapKind.outputDeviceOnly.isUnityGain)
    }

    func testStreamLayoutHelpers() {
        let layout = AudioDevice.streamLayout(channelCounts: [2, 8, 4])
        XCTAssertEqual(layout.map(\.firstChannel), [0, 2, 10])
        XCTAssertEqual(AudioDevice.stream(containing: 3, in: layout), AudioDeviceStreamChannels(index: 1, firstChannel: 2, channelCount: 8))
        XCTAssertEqual(AudioDevice.stream(containing: 13, in: layout)?.index, 2)
        XCTAssertNil(AudioDevice.stream(containing: 14, in: layout))
        XCTAssertEqual(AudioDevice.stream(containingAll: [2, 3], in: layout)?.index, 1)
        XCTAssertNil(AudioDevice.stream(containingAll: [1, 2], in: layout), "spans two streams")
        XCTAssertNil(AudioDevice.stream(containingAll: [], in: layout))
        XCTAssertEqual(layout[1].channels, 2..<10)
    }

    func testStreamTapPlanAndFallbackReasons() {
        let scarlett = AudioDevice.streamLayout(channelCounts: [4])
        XCTAssertEqual(CorrectionEngine.streamTapPlan(mainChannels: [0, 1], streams: scarlett), .stream(scarlett[0]))
        let two = AudioDevice.streamLayout(channelCounts: [2, 2])
        XCTAssertEqual(CorrectionEngine.streamTapPlan(mainChannels: [2, 3], streams: two), .stream(two[1]))
        guard case .fallback = CorrectionEngine.streamTapPlan(mainChannels: [1, 2], streams: two) else {
            return XCTFail("main across streams must fall back")
        }
        guard case .fallback = CorrectionEngine.streamTapPlan(mainChannels: [0, 1], streams: []) else {
            return XCTFail("no streams must fall back")
        }
        guard case .fallback = CorrectionEngine.streamTapPlan(mainChannels: [0, 1], streams: AudioDevice.streamLayout(channelCounts: [128])) else {
            return XCTFail("more than the preallocated channels must fall back")
        }
    }

    func testPairNotesForTheRunningTap() {
        let stream = AudioDeviceStreamChannels(index: 0, firstChannel: 0, channelCount: 4)
        let s23 = CorrectionEngine.PairSetting(channels: [2, 3])
        let s45 = CorrectionEngine.PairSetting(channels: [4, 5], input: .mainMix)
        let s67 = CorrectionEngine.PairSetting(channels: [6, 7], enabled: false)
        XCTAssertTrue(CorrectionEngine.pairTapNotesForTesting([s23], kind: .outputDeviceStream, stream: stream, primary: [0, 1]).isEmpty)
        let off = CorrectionEngine.pairTapNotesForTesting([s45, s67], kind: .outputDeviceStream, stream: stream, primary: [0, 1])
        XCTAssertEqual(off.count, 1, "disabled pairs get no note")
        XCTAssertTrue(off[0].contains("5–6"))
        let global = CorrectionEngine.pairTapNotesForTesting([s23, s45], kind: .global, stream: nil, primary: [0, 1])
        XCTAssertEqual(global.count, 1, "only own-channel pairs fall back to the main mix on a mixdown")
        XCTAssertTrue(global[0].contains("3–4"))
        XCTAssertEqual(CorrectionEngine.PairSetting(channels: [2, 3]).input, .ownChannels)
    }

    func testStatusDefaultsAndResolverAsksForMainMix() throws {
        let s = CorrectionEngine.Status()
        XCTAssertNil(s.tapKind); XCTAssertFalse(s.tapGainUnknown); XCTAssertNil(s.tapFallbackReason); XCTAssertNil(s.tapStream)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MPEngineT49-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ProfileStore(directory: dir)
        var t = AssignmentTable()
        t.assign(UUID(), to: .uid("dev", pair: ChannelPair(2, 3)))
        try store.saveAssignments(t)
        let out = ProfileResolver.Output(uid: "dev", name: "Dev", dataSource: nil, defaultPair: .front, outputChannels: 4)
        XCTAssertEqual(ProfileResolver(store: store).pairSettings(out).map(\.input), [.mainMix],
                       "the channel-pair UI promises the corrected Mac audio on a switched-on pair")
    }

    // MARK: Simulator devices (virtual, silent)

    /// On the Wing Simulator the engine builds a device-stream tap for outs 1–2 (unmuted; virtual device only). Without
    /// the System Audio Recording permission the first-cycle watchdog fails, but the tap kind is reported either way.
    func testWingSimulatorBuildsADeviceStreamTap() throws {
        guard let wing = EngineTestEnv.wing() else { throw XCTSkip("Wing Simulator not installed") }
        let streams = wing.outputStreams()
        print("[t49] Wing output streams: \(streams)")
        XCTAssertFalse(streams.isEmpty)
        XCTAssertEqual(streams.map(\.channelCount).reduce(0, +), wing.outputChannels)
        let engine = CorrectionEngine(configuration: .init(output: .device(uid: wing.uid),
                                                           source: .outputDeviceStream(mute: .unmuted),
                                                           outputChannels: [0, 1], firstCycleTimeout: 0.5,
                                                           watchdogInterval: 0))
        defer { engine.stop() }
        do { try engine.start() } catch { print("[t49] start: \(error)") }
        let s = engine.status
        print("[t49] phase \(s.phase), tap \(String(describing: s.tapKind)), stream \(String(describing: s.tapStream)), fallback \(s.tapFallbackReason ?? "-")")
        if case .running = s.phase {
            XCTAssertEqual(s.tapKind, .outputDeviceStream)
            XCTAssertFalse(s.tapGainUnknown)
            XCTAssertEqual(s.tapChannels, streams.first?.channelCount)
        }
        // Not running (no permission): the plan the engine would use is still the stream tap.
        XCTAssertEqual(CorrectionEngine.streamTapPlan(mainChannels: [0, 1], streams: streams), .stream(streams[0]))
    }
}

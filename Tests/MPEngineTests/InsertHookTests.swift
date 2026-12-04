import CoreAudio
@_spi(Testing) import MPEngine
import MPCore
import MPProfile
import XCTest

/// A C-callable test insert: multiplies every channel by `gain` and adds `offset`, counting calls and the largest
/// frame count it was handed. Context = pointer to a `TestInsertState`.
struct TestInsertState {
    var gain: Float = 1
    var offset: Float = 0
    var calls = 0
    var maxFrames = 0
    var channels = 0
}

final class TestInsert {
    let state: UnsafeMutablePointer<TestInsertState>
    var prepared: [(Double, Int, Int)] = []
    var failPrepare = false
    init(gain: Float = 1, offset: Float = 0) {
        state = .allocate(capacity: 1)
        state.initialize(to: TestInsertState(gain: gain, offset: offset))
    }
    deinit { state.deallocate() }

    static let function: RenderInsert.Function = { ctx, ch, n, frames in
        let s = ctx.assumingMemoryBound(to: TestInsertState.self)
        let p = ch.assumingMemoryBound(to: EQChannelPointer.self)
        s.pointee.calls &+= 1
        if frames > s.pointee.maxFrames { s.pointee.maxFrames = frames }
        s.pointee.channels = n
        let g = s.pointee.gain, o = s.pointee.offset
        for c in 0..<n { let b = p[c]; for i in 0..<frames { b.base[i * b.stride] = b.base[i * b.stride] * g + o } }
    }

    func insert(latency: Int = 0) -> RenderInsert {
        RenderInsert(context: UnsafeMutableRawPointer(state), function: Self.function, latencyFrames: latency, owner: self,
                     prepare: { [unowned self] rate, ch, maxF in
                         if self.failPrepare { throw CorrectionEngineError.invalidConfiguration("test prepare failure") }
                         self.prepared.append((rate, ch, maxF))
                     })
    }
}

/// Builds tap-aggregate-shaped buffer lists: input buffer 0 = device inputs (ignored), buffer 1 = interleaved tap;
/// output = one interleaved buffer of `outChannels` channels.
final class CycleBuffers {
    let frames: Int
    let inABL: UnsafeMutableAudioBufferListPointer
    let outABL: UnsafeMutableAudioBufferListPointer
    let devIn: UnsafeMutablePointer<Float>
    let tap: UnsafeMutablePointer<Float>
    let out: UnsafeMutablePointer<Float>
    let outChannels: Int

    init(frames: Int, outChannels: Int = 4, fill: (Int, Int) -> Float) {
        self.frames = frames
        self.outChannels = outChannels
        inABL = AudioBufferList.allocate(maximumBuffers: 2)
        outABL = AudioBufferList.allocate(maximumBuffers: 1)
        devIn = .allocate(capacity: 2 * frames); devIn.initialize(repeating: 9, count: 2 * frames)
        tap = .allocate(capacity: 2 * frames)
        for i in 0..<frames { tap[2 * i] = fill(0, i); tap[2 * i + 1] = fill(1, i) }
        out = .allocate(capacity: outChannels * frames); out.initialize(repeating: 0, count: outChannels * frames)
        inABL[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * frames), mData: devIn)
        inABL[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * frames), mData: tap)
        outABL[0] = AudioBuffer(mNumberChannels: UInt32(outChannels), mDataByteSize: UInt32(4 * outChannels * frames), mData: out)
    }

    deinit {
        free(inABL.unsafeMutablePointer); free(outABL.unsafeMutablePointer)
        devIn.deallocate(); tap.deallocate(); out.deallocate()
    }

    func output(_ ch: Int, _ i: Int) -> Float { out[outChannels * i + ch] }
}

final class InsertHookTests: XCTestCase {

    /// pre (×0.5) → EQ (preamp −6.0206 dB = ×0.5) → post (×4, +0.01): output = 4·(0.25·x) + 0.01 = x + 0.01, on the
    /// chosen device channels only; frames above `maxFrames` are sliced.
    func testPreAndPostInsertsRunInOrderAroundTheEQ() throws {
        let frames = 1_000
        let r = EQRenderer()
        try r.setEQ(StereoEQ(linked: EQSettings(preampDB: 20 * log10(0.5), filters: [])), immediate: true)
        r.setBypass(false)
        let buf = CycleBuffers(frames: frames) { c, i in Float(sin(Double(i) * 0.01 + Double(c))) * 0.3 }
        let pre = TestInsert(gain: 0.5), post = TestInsert(gain: 4, offset: 0.01)
        let status = CorrectionEngine.simulateIOCycle(
            renderer: r, outputChannels: [1, 3], sampleRate: 48_000, input: buf.inABL.unsafePointer,
            output: buf.outABL.unsafeMutablePointer, frameCount: frames, tapFirstChannel: 2, tapChannelCount: 2,
            pre: pre.insert(latency: 7), post: post.insert(latency: 5), maxFrames: 256)
        for i in 0..<frames {
            XCTAssertEqual(buf.output(0, i), 0); XCTAssertEqual(buf.output(2, i), 0)
            XCTAssertEqual(buf.output(1, i), buf.tap[2 * i] + 0.01, accuracy: 1e-5)
            XCTAssertEqual(buf.output(3, i), buf.tap[2 * i + 1] + 0.01, accuracy: 1e-5)
        }
        XCTAssertEqual(pre.state.pointee.calls, 4, "1000 frames in 256-frame slices")
        XCTAssertEqual(pre.state.pointee.maxFrames, 256)
        XCTAssertEqual(pre.state.pointee.channels, 2)
        XCTAssertEqual(post.state.pointee.calls, 4)
        XCTAssertEqual(status.latency?.insertFrames, 12)
        XCTAssertEqual(status.latency?.addedFrames, 12)
        // The tap buffer itself is untouched (the pre insert runs on a scratch copy).
        XCTAssertEqual(buf.tap[0], Float(sin(0.0)) * 0.3)
    }

    func testNoInsertsMatchesPlainRenderer() throws {
        let frames = 600
        let r = EQRenderer()
        let eq = StereoEQ(linked: TestProfiles.speakers)
        try r.setEQ(eq, immediate: true)
        var rng = Noise(seed: 5)
        let noise = (0..<2).map { _ in rng.block(frames, amplitude: 0.1) }
        let buf = CycleBuffers(frames: frames, outChannels: 2) { c, i in noise[c][i] }
        _ = CorrectionEngine.simulateIOCycle(renderer: r, outputChannels: [0, 1], sampleRate: 48_000,
                                             input: buf.inABL.unsafePointer, output: buf.outABL.unsafeMutablePointer,
                                             frameCount: frames, tapFirstChannel: 2, tapChannelCount: 2, maxFrames: 128)
        let ref = EQRenderer()
        try ref.setEQ(eq, immediate: true)
        var expected = noise
        ref.process(&expected)
        for i in 0..<frames {
            XCTAssertEqual(buf.output(0, i), expected[0][i], accuracy: 1e-7)
            XCTAssertEqual(buf.output(1, i), expected[1][i], accuracy: 1e-7)
        }
    }

    /// Output meter: a full-scale-ish sine reads its peak exactly; RMS converges to peak − 3.01 dB.
    func testOutputMeterReadsPeakAndRMS() throws {
        let r = EQRenderer()
        try r.setEQ(nil, immediate: true)
        let frames = 480
        let amp: Float = 0.5
        let buf = CycleBuffers(frames: frames, outChannels: 2) { c, i in
            c == 0 ? amp * Float(sin(2 * Double.pi * 1_000 * Double(i) / 48_000)) : 0
        }
        let (keep, body) = CorrectionEngine.makeIOCycleBody(renderer: r, outputChannels: [0, 1], sampleRate: 48_000,
                                                            tapFirstChannel: 2, tapChannelCount: 2)
        for _ in 0..<300 { body(buf.inABL.unsafePointer, buf.outABL.unsafeMutablePointer, frames) }   // 3 s
        let level = try XCTUnwrap(CorrectionEngine.ioCycleStatus(keep).outputLevel)
        XCTAssertEqual(level.peakDBFS.count, 2)
        XCTAssertEqual(level.peakDBFS[0], 20 * log10(Double(amp)), accuracy: 0.01)
        XCTAssertEqual(level.rmsDBFS[0], 20 * log10(Double(amp)) - 3.0103, accuracy: 0.05)
        XCTAssertEqual(level.peakDBFS[1], CorrectionEngine.OutputLevel.floorDB)
        XCTAssertEqual(level.maxPeakDBFS, level.peakDBFS[0])
        XCTAssertEqual(level.fastRMSDBFS[0], level.rmsDBFS[0], accuracy: 0.05, "T72: same steady-state reading")
        XCTAssertEqual(level.maxFastRMSDBFS, level.fastRMSDBFS[0])
    }

    /// T72: the fast RMS (for the menu-bar VU needle) settles within ~150 ms of a step; the 300 ms RMS is far off.
    func testFastOutputRMSFollowsAStepQuickly() throws {
        let r = EQRenderer()
        try r.setEQ(nil, immediate: true)
        let frames = 480   // 10 ms
        let amp: Float = 0.5
        let buf = CycleBuffers(frames: frames, outChannels: 2) { _, i in amp * Float(sin(2 * Double.pi * 1_000 * Double(i) / 48_000)) }
        let (keep, body) = CorrectionEngine.makeIOCycleBody(renderer: r, outputChannels: [0, 1], sampleRate: 48_000,
                                                            tapFirstChannel: 2, tapChannelCount: 2)
        for _ in 0..<15 { body(buf.inABL.unsafePointer, buf.outABL.unsafeMutablePointer, frames) }   // 150 ms
        let level = try XCTUnwrap(CorrectionEngine.ioCycleStatus(keep).outputLevel)
        let steady = 20 * log10(Double(amp)) - 3.0103
        XCTAssertEqual(level.fastRMSDBFS[0], steady, accuracy: 0.5)
        XCTAssertLessThan(level.rmsDBFS[0], steady - 1.5, "the 300 ms RMS is still rising")
    }

    /// The live swap path: the IO body adopts posted insert pairs on its next cycle.
    func testPostedInsertsAreAdoptedOnTheNextCycle() throws {
        let r = EQRenderer()
        try r.setEQ(nil, immediate: true)
        let frames = 64
        let buf = CycleBuffers(frames: frames, outChannels: 2) { _, _ in 0.25 }
        let (keep, body) = CorrectionEngine.makeIOCycleBody(renderer: r, outputChannels: [0, 1], sampleRate: 48_000,
                                                            tapFirstChannel: 2, tapChannelCount: 2)
        body(buf.inABL.unsafePointer, buf.outABL.unsafeMutablePointer, frames)
        XCTAssertEqual(buf.output(0, 10), 0.25, accuracy: 1e-6)
        let post = TestInsert(gain: 2)
        let g = CorrectionEngine.postIOCycleInserts(keep, pre: nil, post: post.insert(latency: 3))
        XCTAssertLessThan(CorrectionEngine.adoptedIOCycleInsertGeneration(keep), g)
        body(buf.inABL.unsafePointer, buf.outABL.unsafeMutablePointer, frames)
        XCTAssertEqual(CorrectionEngine.adoptedIOCycleInsertGeneration(keep), g)
        XCTAssertEqual(buf.output(0, 10), 0.5, accuracy: 1e-6)
        XCTAssertEqual(CorrectionEngine.ioCycleStatus(keep).latency?.insertFrames, 3)
        CorrectionEngine.postIOCycleInserts(keep, pre: nil, post: nil)
        body(buf.inABL.unsafePointer, buf.outABL.unsafeMutablePointer, frames)
        XCTAssertEqual(buf.output(0, 10), 0.25, accuracy: 1e-6)
        withExtendedLifetime(post) {}
    }

    /// The IO body with pre + post inserts and metering makes no Swift allocation/ARC calls, also while another
    /// thread keeps posting new insert pairs.
    func testIOCycleWithInsertsIsRealtimeSafeDuringSwaps() throws {
        let probe = RuntimeProbe.shared
        try XCTSkipUnless(probe.available, "Swift runtime instrumentation hooks not found")
        let r = EQRenderer()
        try r.setEQ(StereoEQ(linked: TestProfiles.tenBand), immediate: true)
        let frames = 512
        let buf = CycleBuffers(frames: frames, outChannels: 2) { _, i in Float(i % 64) / 640 }
        let a = TestInsert(gain: 0.9), b = TestInsert(gain: 1.1), c = TestInsert(gain: 1)
        let (keep, body) = CorrectionEngine.makeIOCycleBody(renderer: r, outputChannels: [0, 1], sampleRate: 48_000,
                                                            tapFirstChannel: 2, tapChannelCount: 2,
                                                            pre: a.insert(), post: b.insert())
        let input = buf.inABL.unsafePointer, output = buf.outABL.unsafeMutablePointer
        body(input, output, frames)
        let stop = UnsafeMutablePointer<Int>.allocate(capacity: 1); stop.initialize(to: 0)
        defer { stop.deallocate() }
        let (ia, ib, ic) = (a.insert(), b.insert(), c.insert())
        let control = Thread {
            var k = 0
            while stop.pointee == 0 {
                switch k % 3 {
                case 0: CorrectionEngine.postIOCycleInserts(keep, pre: ic, post: ia)
                case 1: CorrectionEngine.postIOCycleInserts(keep, pre: nil, post: ib)
                default: CorrectionEngine.postIOCycleInserts(keep, pre: ia, post: nil)
                }
                k += 1
                usleep(200)
            }
        }
        control.start()
        let counts = probe.measure { for _ in 0..<3_000 { body(input, output, frames) } }
        stop.pointee = 1
        while !control.isFinished { usleep(1_000) }
        print("[rt-safety] IOProc body with inserts + meter ×3000 during swaps (\(EngineTestEnv.isOptimized ? "release" : "debug")): "
              + "allocs \(counts.allocs), retains \(counts.retains), releases \(counts.releases); adopted generation "
              + "\(CorrectionEngine.adoptedIOCycleInsertGeneration(keep))")
        XCTAssertGreaterThan(CorrectionEngine.adoptedIOCycleInsertGeneration(keep), 10)
        XCTAssertEqual(counts.allocs, 0)
        if EngineTestEnv.isOptimized {
            XCTAssertEqual(counts.retains, 0)
            XCTAssertEqual(counts.releases, 0)
        } else {
            XCTAssertLessThanOrEqual(counts.retains, 2 * 3_000)
        }
        withExtendedLifetime((a, b, c, keep)) {}
    }

    /// Without a running stream, setInserts only stores; status reflects it. Public Status init for fakes.
    func testSetInsertsWhileStoppedAndPublicStatusInit() {
        let engine = CorrectionEngine(configuration: .init(output: .device(uid: "nope"), source: .global(mute: .unmuted)))
        let pre = TestInsert()
        engine.setInserts(pre: pre.insert(), post: nil)
        XCTAssertTrue(engine.status.hasPreInsert)
        XCTAssertFalse(engine.status.hasPostInsert)
        XCTAssertTrue(pre.prepared.isEmpty, "prepare runs only when a stream is built")
        engine.setInserts(pre: nil, post: nil)
        XCTAssertFalse(engine.status.hasPreInsert)

        let s = CorrectionEngine.Status(phase: .running,
                                        output: .init(uid: "u", name: "Speakers", channels: [0, 1]),
                                        sampleRate: 48_000,
                                        latency: .init(ioDeltaFrames: 512, bufferFrames: 256, insertFrames: 96),
                                        outputLevel: .init(peakDBFS: [-6, -12], rmsDBFS: [-9, -15]))
        XCTAssertEqual(s.latency?.addedFrames, 608)
        XCTAssertEqual(s.outputLevel?.maxPeakDBFS, -6)
        XCTAssertEqual(CorrectionEngine.Status().phase, .stopped)
    }

    /// Tap options for every source map onto MPAudio's `SystemAudioTap.Options` (no tap is created).
    func testTapOptionsForSources() throws {
        let g = try CorrectionEngine.tapOptionsForTesting(.global(mute: .mutedWhenTapped, excludedPIDs: [42]), outputDeviceUID: "dev")
        XCTAssertNil(g.deviceUID); XCTAssertNil(g.includedPIDs); XCTAssertEqual(g.excludedPIDs, [42]); XCTAssertTrue(g.excludeCurrentProcess)
        let d = try CorrectionEngine.tapOptionsForTesting(.outputDeviceOnly(mute: .unmuted), outputDeviceUID: "dev")
        XCTAssertEqual(d.deviceUID, "dev"); XCTAssertNil(d.stream)
        // A pid without a HAL audio-process object is refused up front; this test process may or may not have one.
        do {
            let p = try CorrectionEngine.tapOptionsForTesting(.processes(pids: [getpid()], deviceUID: "dev", stream: 1), outputDeviceUID: "x")
            XCTAssertEqual(p.includedPIDs, [getpid()]); XCTAssertEqual(p.deviceUID, "dev"); XCTAssertEqual(p.stream, 1)
        } catch let e as CorrectionEngineError {
            guard case .invalidConfiguration = e else { return XCTFail("\(e)") }
        }
    }
}

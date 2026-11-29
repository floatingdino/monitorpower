import CoreAudio
@_spi(Testing) import MPEngine
import MPCore
import MPProfile
import XCTest

/// The IOProc body on hand-built buffer lists shaped like the tap aggregate's (device inputs, then tap).
final class IOCycleTests: XCTestCase {
    func testTapChannelsAreEqualisedIntoChosenOutputChannels() throws {
        let frames = 512
        let r = EQRenderer()
        let eq = StereoEQ(left: TestProfiles.speakers, right: TestProfiles.headphonesRight)
        try r.setEQ(eq, immediate: true)

        // Input list: buffer 0 = output device's own 2 inputs (must be ignored), buffer 1 = 2-ch interleaved tap.
        let inABL = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(inABL.unsafeMutablePointer) }
        let devIn = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames); devIn.initialize(repeating: 9, count: 2 * frames)
        let tap = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames)
        var rng = Noise(seed: 99)
        let left = rng.block(frames, amplitude: 0.1), right = rng.block(frames, amplitude: 0.1)
        for i in 0..<frames { tap[2 * i] = left[i]; tap[2 * i + 1] = right[i] }
        inABL[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * frames), mData: devIn)
        inABL[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * frames), mData: tap)
        // Output list: one 4-channel interleaved buffer; render to channels 2/3.
        let outABL = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(outABL.unsafeMutablePointer) }
        let out = UnsafeMutablePointer<Float>.allocate(capacity: 4 * frames); out.initialize(repeating: 0, count: 4 * frames)
        outABL[0] = AudioBuffer(mNumberChannels: 4, mDataByteSize: UInt32(16 * frames), mData: out)
        defer { devIn.deallocate(); tap.deallocate(); out.deallocate() }

        let status = CorrectionEngine.simulateIOCycle(renderer: r, outputChannels: [2, 3], sampleRate: 48_000,
                                                      input: inABL.unsafePointer, output: outABL.unsafeMutablePointer,
                                                      frameCount: frames, tapFirstChannel: 2, tapChannelCount: 2,
                                                      inputSampleTime: 1_000, outputSampleTime: 2_200)
        let ref = EQRenderer()
        try ref.setEQ(eq, immediate: true)
        var expected = [left, right]
        ref.process(&expected)
        for i in 0..<frames {
            XCTAssertEqual(out[4 * i], 0); XCTAssertEqual(out[4 * i + 1], 0)
            XCTAssertEqual(out[4 * i + 2], expected[0][i])
            XCTAssertEqual(out[4 * i + 3], expected[1][i])
        }
        XCTAssertEqual(status.cycles, 1)
        XCTAssertEqual(status.latency?.ioDeltaFrames, 1_200)
        XCTAssertGreaterThan(status.peakCallbackLoad, 0)
    }

    /// The whole IOProc body (buffer-list walk, timing, renderer) makes no Swift runtime allocation/ARC calls.
    func testIOCycleBodyIsRealtimeSafe() throws {
        let probe = RuntimeProbe.shared
        try XCTSkipUnless(probe.available, "Swift runtime instrumentation hooks not found")
        let frames = 512
        let r = EQRenderer()
        try r.setEQ(StereoEQ(linked: TestProfiles.tenBand), immediate: true)
        let inABL = AudioBufferList.allocate(maximumBuffers: 2)
        let outABL = AudioBufferList.allocate(maximumBuffers: 1)
        let devIn = UnsafeMutablePointer<Float>.allocate(capacity: 48 * frames); devIn.initialize(repeating: 0, count: 48 * frames)
        let tap = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames); tap.initialize(repeating: 0.01, count: 2 * frames)
        let out = UnsafeMutablePointer<Float>.allocate(capacity: 48 * frames); out.initialize(repeating: 0, count: 48 * frames)
        defer { free(inABL.unsafeMutablePointer); free(outABL.unsafeMutablePointer); devIn.deallocate(); tap.deallocate(); out.deallocate() }
        inABL[0] = AudioBuffer(mNumberChannels: 48, mDataByteSize: UInt32(4 * 48 * frames), mData: devIn)
        inABL[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * frames), mData: tap)
        outABL[0] = AudioBuffer(mNumberChannels: 48, mDataByteSize: UInt32(4 * 48 * frames), mData: out)
        let (keep, body) = CorrectionEngine.makeIOCycleBody(renderer: r, outputChannels: [0, 1], sampleRate: 48_000,
                                                            tapFirstChannel: 48, tapChannelCount: 2)
        let input = inABL.unsafePointer, output = outABL.unsafeMutablePointer
        body(input, output, frames)
        let counts = probe.measure { for _ in 0..<2_000 { body(input, output, frames) } }
        withExtendedLifetime(keep) {}
        print("[rt-safety] IOProc body ×2000 (\(EngineTestEnv.isOptimized ? "release" : "debug")): allocs \(counts.allocs), retains \(counts.retains), releases \(counts.releases)")
        XCTAssertEqual(counts.allocs, 0)
        if EngineTestEnv.isOptimized {
            XCTAssertEqual(counts.retains, 0)
            XCTAssertEqual(counts.releases, 0)
        } else {
            // Unoptimised builds retain closure contexts around calls (lock-free atomics, never blocking or
            // freeing here); the shipping configuration is release, asserted above.
            XCTAssertLessThanOrEqual(counts.retains, 2 * 2_000)
        }
    }
}

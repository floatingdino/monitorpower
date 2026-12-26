import CoreAudio
import Foundation
@_spi(Testing) import RTEngine
import RTCore
import RTProfile
import XCTest

/// CPU cost of the whole IO cycle in the product's shape (stereo interleaved device-stream tap, 10 biquads per channel,
/// 256 frames at 48 kHz), and of the status reads the UI polls. `[io-perf]` lines also print a hash of the rendered
/// samples: run them before and after a DSP optimisation to check that the audio did not change by a single bit.
final class IOCyclePerformanceTests: XCTestCase {
    private struct Result {
        var ns: Double
        var hash: UInt64
        var status: CorrectionEngine.Status
        var loudness: OutputLoudness?
    }

    /// Runs `cycles` IO cycles over 1 s of looped stereo input; `prepare` runs on the renderer before the first one.
    private func run(amplitude: Float, frames: Int = 256, spectrum: Bool = false, unlinked: Bool = false,
                     prepare: (EQRenderer) throws -> Void = { _ in }) throws -> Result {
        let cycles = EngineTestEnv.isOptimized ? 6_000 : 250
        let r = EQRenderer()
        let left = TestProfiles.tenBand
        var right = left
        if unlinked { right.preampDB -= 1; right.filters.removeLast(3) }
        try r.setEQ(unlinked ? StereoEQ(left: left, right: right) : StereoEQ(linked: left), immediate: true)
        try prepare(r)
        let (keep, body) = CorrectionEngine.makeIOCycleBody(renderer: r, outputChannels: [0, 1], sampleRate: 48_000,
                                                            tapFirstChannel: 0, tapChannelCount: 2, tapStreamFirstChannel: 0)
        let blocks = 187
        let source = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames * blocks)
        let out = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames)
        out.initialize(repeating: 0, count: 2 * frames)
        let inABL = AudioBufferList.allocate(maximumBuffers: 1), outABL = AudioBufferList.allocate(maximumBuffers: 1)
        defer { source.deallocate(); out.deallocate(); free(inABL.unsafeMutablePointer); free(outABL.unsafeMutablePointer) }
        var rng = Noise(seed: 11)
        for i in 0..<(2 * frames * blocks) { source[i] = rng.next() * amplitude }
        outABL[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * frames), mData: out)
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        func cycle(_ k: Int) {
            inABL[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * frames), mData: source + 2 * frames * (k % blocks))
            body(inABL.unsafePointer, outABL.unsafeMutablePointer, frames)
        }
        for k in 0..<500 {
            cycle(k)
            for i in 0..<(2 * frames) { hash = (hash ^ UInt64(out[i].bitPattern)) &* 0x0000_0100_0000_01b3 }
        }
        var best = Double.infinity
        for _ in 0..<5 {
            if spectrum { CorrectionEngine.armIOCycleSpectrum(keep) }
            let t0 = DispatchTime.now().uptimeNanoseconds
            for k in 0..<(cycles / 5) { cycle(k) }
            best = min(best, Double(DispatchTime.now().uptimeNanoseconds - t0) / Double(cycles / 5))
        }
        let status = CorrectionEngine.ioCycleStatus(keep)
        return Result(ns: best, hash: hash, status: status, loudness: CorrectionEngine.ioCycleLoudness(keep, meter: LoudnessMeter()))
    }

    func testPerformanceOfTheWholeIOCycle() throws {
        let period = 256.0 / 48_000 * 1e9
        func report(_ name: String, _ r: Result) {
            print(String(format: "[io-perf] %@: %.2f µs/cycle = %.3f %% of the buffer period; output hash %016llx; TP %.4f dBTP, M %.4f LUFS (%@)",
                         name.padding(toLength: 22, withPad: " ", startingAt: 0), r.ns / 1000, 100 * r.ns / period, r.hash,
                         r.status.outputLevel?.maxTruePeakDBTP ?? .nan, r.loudness?.momentaryLUFS ?? .nan,
                         EngineTestEnv.isOptimized ? "release" : "debug"))
        }
        let linked = try run(amplitude: 0.1)
        report("linked", linked)
        report("different L/R", try run(amplitude: 0.1, unlinked: true))
        report("spectrum on screen", try run(amplitude: 0.1, spectrum: true))
        report("limiting", try run(amplitude: 1.6))
        report("bypassed", try run(amplitude: 0.1) { $0.setBypass(true) })
        report("L/R delay", try run(amplitude: 0.1) {
            try $0.setEQ(StereoEQ(linked: TestProfiles.tenBand),
                         alignment: ChannelAlignment(left: ChannelTrim(delayMS: 1.3), right: ChannelTrim(levelDB: -1)), immediate: true)
        })
        report("silence", try run(amplitude: 0))
        XCTAssertLessThan(linked.ns / period, (EngineTestEnv.isOptimized ? 0.02 : 1) * EngineTestEnv.wallClockSlack)
    }
}

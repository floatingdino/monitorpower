import Foundation
import MPCore
import MPEngine
import MPProfile
import XCTest

/// Realtime-safety and CPU cost of `EQRenderer.process`.
final class RealtimeSafetyTests: XCTestCase {

    private func buffers(channels: Int, frames: Int) -> (UnsafeMutablePointer<Float>, UnsafeMutablePointer<EQChannelPointer>) {
        let data = UnsafeMutablePointer<Float>.allocate(capacity: channels * frames)
        var rng = Noise(seed: 77)
        for i in 0..<(channels * frames) { data[i] = rng.next() * 0.1 }
        let ptrs = UnsafeMutablePointer<EQChannelPointer>.allocate(capacity: channels)
        // Interleaved, like a Core Audio stream buffer.
        for c in 0..<channels { (ptrs + c).initialize(to: EQChannelPointer(base: data + c, stride: channels)) }
        return (data, ptrs)
    }

    /// No Swift runtime allocation and no retain/release on the audio thread — while another thread keeps
    /// posting new programs and toggling bypass (exercising the mailbox, crossfades and slot recycling).
    func testProcessDoesNotAllocateOrTouchARC() throws {
        let probe = RuntimeProbe.shared
        try XCTSkipUnless(probe.available, "Swift runtime instrumentation hooks not found")
        // Sanity: the probe sees allocations.
        let sanity = probe.measure { let a = [Int](repeating: 1, count: 100 + Int.random(in: 0..<2)); XCTAssertEqual(a.count > 0, true) }
        XCTAssertGreaterThan(sanity.allocs, 0, "probe must detect a Swift allocation")

        let r = EQRenderer()
        try r.setEQ(StereoEQ(linked: TestProfiles.tenBand), immediate: true)
        let (data, ptrs) = buffers(channels: 2, frames: 512)
        defer { data.deallocate(); ptrs.deallocate() }
        r.process(inputs: ptrs, inputCount: 2, outputs: ptrs, outputCount: 2, frameCount: 512)   // warm-up

        let stop = UnsafeMutablePointer<Int>.allocate(capacity: 1); stop.initialize(to: 0)
        defer { stop.deallocate() }
        let control = Thread {
            var k = 0
            while stop.pointee == 0 {
                try? r.setEQ(StereoEQ(linked: k % 2 == 0 ? TestProfiles.speakers : TestProfiles.tenBand))
                r.setBypass(k % 7 == 3)
                k += 1
                usleep(300)
            }
        }
        control.start()
        let counts = probe.measure {
            for _ in 0..<4_000 {
                r.process(inputs: ptrs, inputCount: 2, outputs: ptrs, outputCount: 2, frameCount: 512)
                for i in 0..<1024 where abs(data[i]) > 0.5 { data[i] *= 0.1 }   // keep the feedback loop tame
            }
        }
        stop.pointee = 1
        while !control.isFinished { usleep(1_000) }
        let st = r.statistics()
        print("[rt-safety] EQRenderer.process ×4000: swift allocs \(counts.allocs), retains \(counts.retains), releases \(counts.releases); "
              + "program swaps \(st.programSwaps) (\(EngineTestEnv.isOptimized ? "release" : "debug") build)")
        XCTAssertGreaterThan(st.programSwaps, 20, "control thread must have exercised the hand-off")
        XCTAssertEqual(counts.allocs, 0)
        XCTAssertEqual(counts.retains, 0)
        XCTAssertEqual(counts.releases, 0)
    }

    /// 10 biquads, stereo, 512 frames. Budget: < 1 % of the 10.67 ms buffer period in a release build.
    func testPerformanceTenBiquadsStereo512() throws {
        let r = EQRenderer()
        try r.setEQ(StereoEQ(linked: TestProfiles.tenBand), immediate: true)
        let (data, ptrs) = buffers(channels: 2, frames: 512)
        defer { data.deallocate(); ptrs.deallocate() }
        let input = Array(UnsafeBufferPointer(start: data, count: 1024))
        func run(_ n: Int) -> Double {
            let t0 = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<n {
                r.process(inputs: ptrs, inputCount: 2, outputs: ptrs, outputCount: 2, frameCount: 512)
                data.update(from: input, count: 1024)
            }
            return Double(DispatchTime.now().uptimeNanoseconds - t0) / Double(n)
        }
        _ = run(200)
        let copyCost: Double = {
            let t0 = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<5_000 { data.update(from: input, count: 1024) }
            return Double(DispatchTime.now().uptimeNanoseconds - t0) / 5_000
        }()
        let perCall = max(0, run(5_000) - copyCost)
        let period = 512.0 / 48_000 * 1e9
        // Also the crossfade worst case (two cascades running).
        var cfg = EQRenderer.Configuration(); cfg.transitionSeconds = 100
        let rx = EQRenderer(configuration: cfg)
        try rx.setEQ(StereoEQ(linked: TestProfiles.tenBand), immediate: true)
        rx.process(inputs: ptrs, inputCount: 2, outputs: ptrs, outputCount: 2, frameCount: 512)
        try rx.setEQ(StereoEQ(linked: TestProfiles.speakers))
        let t0 = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<2_000 { rx.process(inputs: ptrs, inputCount: 2, outputs: ptrs, outputCount: 2, frameCount: 512); data.update(from: input, count: 1024) }
        let fadeCall = Double(DispatchTime.now().uptimeNanoseconds - t0) / 2_000 - copyCost
        XCTAssertTrue(rx.statistics().crossfading)
        let build = EngineTestEnv.isOptimized ? "release" : "debug"
        print(String(format: "[perf] %@: 10 biquads × 2 ch × 512 frames = %.1f µs/call = %.3f%% of 10.67 ms; during crossfade %.1f µs (%.3f%%)",
                     build, perCall / 1000, 100 * perCall / period, fadeCall / 1000, 100 * fadeCall / period))
        if EngineTestEnv.isOptimized {
            XCTAssertLessThan(perCall / period, 0.01)
        } else {
            XCTAssertLessThan(perCall / period, 0.5, "debug build sanity bound (unoptimised; the budget applies to release)")
        }
    }
}

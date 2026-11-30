import CoreAudio
import Foundation
import MPCore
@_spi(Testing) import MPEngine
import MPProfile
import XCTest

/// T43: per-channel delay line, level trim and polarity in `EQRenderer` (main output and per-pair lanes).
final class T43ChannelAlignmentTests: XCTestCase {

    // MARK: Helpers

    private func renderer(maxChannels: Int = 2, limiter: Bool = true, transition: Double = 0.02,
                          mode: EQRenderer.BypassMode = .levelMatched, rate: Double = 48_000) -> EQRenderer {
        var cfg = EQRenderer.Configuration(maxChannels: maxChannels, transitionSeconds: transition, bypassMode: mode)
        cfg.limiter.enabled = limiter
        return EQRenderer(configuration: cfg, sampleRate: rate)
    }

    /// Renders `input` (stereo, planar) in callbacks of `block` frames through planar pointers.
    private func render(_ r: EQRenderer, _ input: [[Float]], block: Int) -> [[Float]] {
        let frames = input[0].count, ch = input.count
        var out = input.map { _ in [Float](repeating: 0, count: frames) }
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: ch * block)
        defer { buf.deallocate() }
        let ptrs = UnsafeMutablePointer<EQChannelPointer>.allocate(capacity: ch)
        defer { ptrs.deallocate() }
        for c in 0..<ch { ptrs[c] = EQChannelPointer(base: buf + c * block, stride: 1) }
        var done = 0
        while done < frames {
            let n = min(block, frames - done)
            for c in 0..<ch { for i in 0..<n { buf[c * block + i] = input[c][done + i] } }
            r.process(inputs: ptrs, inputCount: ch, outputs: ptrs, outputCount: ch, frameCount: n)
            for c in 0..<ch { for i in 0..<n { out[c][done + i] = buf[c * block + i] } }
            done += n
        }
        return out
    }

    private func noise(_ n: Int, seed: UInt64, amplitude: Float = 0.25) -> [Float] {
        var g = Noise(seed: seed); return g.block(n, amplitude: amplitude)
    }

    private func twoTones(_ n: Int, amplitude: Float = 0.4) -> [Float] {
        (0..<n).map { i in
            let t = Double(i) / 48_000
            return amplitude * Float(0.6 * sin(2 * .pi * 1_000 * t) + 0.4 * sin(2 * .pi * 97 * t))
        }
    }

    // MARK: Model

    func testNeutralAlignmentAndHeadroomOffset() {
        XCTAssertTrue(ChannelAlignment.none.isNeutral)
        var a = ChannelAlignment(left: ChannelTrim(levelDB: -2), right: ChannelTrim(levelDB: 3))
        XCTAssertEqual(a.headroomOffsetDB, 3)
        XCTAssertEqual(a.appliedLevelDB(.left), -5)
        XCTAssertEqual(a.appliedLevelDB(.right), 0)
        a.right.levelDB = 40   // clamped
        XCTAssertEqual(a.right.levelDB, 6)
        a.left.delayMS = -1
        XCTAssertEqual(a.left.delayMS, 0)
        a.left.delayMS = 12
        XCTAssertEqual(a.left.delayMS, 10)
        XCTAssertEqual(ChannelAlignment.centimetres(forDelayMS: 1), 34.3, accuracy: 1e-9)
        XCTAssertEqual(ChannelAlignment.delayMS(forCentimetres: 34.3), 1, accuracy: 1e-9)
    }

    // MARK: Exactness

    /// A neutral alignment (default argument, explicit `.none`, or neutral trims) changes nothing, bit for bit.
    func testNeutralAlignmentIsBitExactNoOp() throws {
        let x = [noise(20_000, seed: 1), noise(20_000, seed: 2)]
        let eqs: [StereoEQ?] = [nil, StereoEQ(linked: TestProfiles.speakers),
                                StereoEQ(left: TestProfiles.speakers, right: TestProfiles.tenBand)]
        for eq in eqs {
            let a = renderer(), b = renderer(), c = renderer()
            try a.setEQ(eq, immediate: true)
            try b.setEQ(eq, alignment: .none, immediate: true)
            try c.setEQ(eq, alignment: ChannelAlignment(left: ChannelTrim(levelDB: 0, delayMS: 0), right: .neutral), immediate: true)
            let ya = render(a, x, block: 333), yb = render(b, x, block: 333), yc = render(c, x, block: 333)
            XCTAssertEqual(ya, yb); XCTAssertEqual(ya, yc)
            XCTAssertEqual(b.latencyFrames, 0)
            if eq == nil { XCTAssertEqual(ya, x, "flat + neutral = input exactly") }
        }
    }

    /// An impulse (and arbitrary noise) arrives exactly N samples later, bit-exact, across callbacks of odd sizes
    /// that wrap the ring several times; the other channel is untouched.
    func testDelayLineIsSampleExact() throws {
        for block in [37, 512, 1500, 4096] {
            let r = renderer()
            let a = ChannelAlignment(left: ChannelTrim(delayMS: 1), right: .neutral)   // 48 samples at 48 kHz
            try r.setEQ(nil, alignment: a, immediate: true)
            XCTAssertEqual(r.channelDelaySamples, [48, 0])
            XCTAssertEqual(r.latencyFrames, 48)
            let n = 30_000
            var x = [noise(n, seed: 3), noise(n, seed: 4)]
            x[0][0] = 0.9   // impulse at t = 0
            let y = render(r, x, block: block)
            XCTAssertEqual(Array(y[0][0..<48]), [Float](repeating: 0, count: 48), "block \(block)")
            XCTAssertEqual(y[0][48], 0.9)
            XCTAssertEqual(Array(y[0][48...]), Array(x[0][..<(n - 48)]), "block \(block): delayed content bit-exact")
            XCTAssertEqual(y[1], x[1], "block \(block): undelayed channel bit-exact")
        }
    }

    /// Delays are rounded to whole samples at the running rate and recomputed on a rate change; requests beyond the
    /// preallocated line are clamped.
    func testDelayRoundingAndCapacity() throws {
        let r = renderer()
        try r.setEQ(nil, alignment: ChannelAlignment(left: .neutral, right: ChannelTrim(delayMS: 0.42)), immediate: true)
        XCTAssertEqual(r.channelDelaySamples, [0, 20])   // 20.16 → 20
        try r.setSampleRate(44_100)
        XCTAssertEqual(r.channelDelaySamples, [0, 19])   // 18.52 → 19
        try r.setSampleRate(384_000)
        XCTAssertEqual(r.channelDelaySamples, [0, 161])  // 161.28 → 161
        XCTAssertEqual(EQRenderer.delaySamples(ms: 10, sampleRate: 384_000, maxDelay: r.delayCapacitySamples), 3_840)
        var cfg = EQRenderer.Configuration(maxChannels: 2)
        cfg.maxDelaySampleRate = 48_000
        let small = EQRenderer(configuration: cfg, sampleRate: 96_000)
        try small.setEQ(nil, alignment: ChannelAlignment(left: ChannelTrim(delayMS: 10)), immediate: true)
        XCTAssertEqual(small.delayCapacitySamples, 480)
        XCTAssertEqual(small.latencyFrames, 480, "clamped to the line's length")
        // The clamped delay still renders exactly.
        let x = [noise(4_000, seed: 5), noise(4_000, seed: 6)]
        let y = render(small, x, block: 256)
        XCTAssertEqual(Array(y[0][480...]), Array(x[0][..<(4_000 - 480)]))
    }

    /// Polarity inversion is an exact sign flip (also through an EQ: −1 × the reference renderer's output).
    func testPolarityIsExact() throws {
        let x = [noise(10_000, seed: 7), noise(10_000, seed: 8)]
        let r = renderer()
        try r.setEQ(nil, alignment: ChannelAlignment(right: ChannelTrim(inverted: true)), immediate: true)
        let y = render(r, x, block: 512)
        XCTAssertEqual(y[0], x[0])
        XCTAssertEqual(y[1], x[1].map { -$0 })
        let ref = renderer(), inv = renderer()
        try ref.setEQ(StereoEQ(linked: TestProfiles.speakers), immediate: true)
        try inv.setEQ(StereoEQ(linked: TestProfiles.speakers), alignment: ChannelAlignment(left: ChannelTrim(inverted: true)), immediate: true)
        let yr = render(ref, x, block: 512), yi = render(inv, x, block: 512)
        XCTAssertEqual(yi[0], yr[0].map { -$0 })
        XCTAssertEqual(yi[1], yr[1])
    }

    /// Level trims are exact gains; a positive trim lowers every channel's preamp by itself (relative balance).
    func testLevelTrimGainsAndHeadroomOffset() throws {
        let x = [noise(8_000, seed: 9), noise(8_000, seed: 10)]
        let r = renderer()
        try r.setEQ(nil, alignment: ChannelAlignment(left: ChannelTrim(levelDB: -3), right: ChannelTrim(levelDB: 2)), immediate: true)
        let y = render(r, x, block: 512)
        let gl = Float(pow(10, -5.0 / 20))
        XCTAssertEqual(y[0], x[0].map { $0 * gl }, "left −3 dB − 2 dB offset")
        XCTAssertEqual(y[1], x[1], "right +2 dB − 2 dB offset = unity, bit-exact")
        // expectedResponse includes the applied level.
        XCTAssertEqual(r.expectedResponse(on: [1_000], channel: 0).magnitudeDB[0], -5, accuracy: 1e-9)
    }

    /// Headroom: a +6 dB trim on one channel of a full-scale-ish signal never engages the limiter or raises the peak.
    func testPositiveTrimKeepsHeadroom() throws {
        let n = 24_000
        let sine = (0..<n).map { Float(0.95 * sin(2 * Double.pi * 1_000 * Double($0) / 48_000)) }
        let r = renderer()
        try r.setEQ(StereoEQ(linked: EQSettings(preampDB: 0)), alignment: ChannelAlignment(right: ChannelTrim(levelDB: 6)), immediate: true)
        r.resetStatistics()
        let y = render(r, [sine, sine], block: 512)
        XCTAssertEqual(r.statistics().limitedFrames, 0)
        XCTAssertEqual(y[1].map(abs).max()!, sine.map(abs).max()!, accuracy: 1e-6)
        XCTAssertEqual(Double(y[0].map(abs).max()!), 0.95 * pow(10, -6.0 / 20), accuracy: 1e-4)
    }

    // MARK: Click-free changes

    private func clickRatio(change: (EQRenderer) throws -> Void, eq: StereoEQ? = nil, start: ChannelAlignment = .none,
                            channel: Int = 0) throws -> Float {
        let r = renderer()
        try r.setEQ(eq, alignment: start, immediate: true)
        let n = 188 * 256
        let x = twoTones(n)
        let ptrsBuf = UnsafeMutablePointer<Float>.allocate(capacity: 2 * 256)
        defer { ptrsBuf.deallocate() }
        var out: [Float] = []
        let ptrs = UnsafeMutablePointer<EQChannelPointer>.allocate(capacity: 2)
        defer { ptrs.deallocate() }
        ptrs[0] = EQChannelPointer(base: ptrsBuf, stride: 1); ptrs[1] = EQChannelPointer(base: ptrsBuf + 256, stride: 1)
        var k = 0
        var at = 0
        while k < n {
            if k == 24_064 { try change(r); at = k }
            for i in 0..<256 { ptrsBuf[i] = x[k + i]; ptrsBuf[256 + i] = x[k + i] }
            r.process(inputs: ptrs, inputCount: 2, outputs: ptrs, outputCount: 2, frameCount: 256)
            for i in 0..<256 { out.append(ptrsBuf[channel * 256 + i]) }
            k += 256
        }
        let steady = max(DSPCheck.maxSecondDifference(out, 12_000..<24_000), DSPCheck.maxSecondDifference(out, 36_000..<48_000))
        let during = DSPCheck.maxSecondDifference(out, at..<(at + 2_400))
        return during / steady
    }

    /// Changing delay, polarity or level while playing crossfades like any program swap: no click.
    func testAlignmentChangesAreClickFree() throws {
        let delay = try clickRatio(change: { try $0.setEQ(nil, alignment: ChannelAlignment(left: ChannelTrim(delayMS: 5))) })
        let polarity = try clickRatio(change: { try $0.setEQ(nil, alignment: ChannelAlignment(left: ChannelTrim(inverted: true))) })
        let level = try clickRatio(change: { try $0.setEQ(nil, alignment: ChannelAlignment(left: ChannelTrim(levelDB: -6))) })
        let delayEQ = try clickRatio(change: {
            try $0.setEQ(StereoEQ(linked: TestProfiles.speakers), alignment: ChannelAlignment(left: ChannelTrim(delayMS: 7.3, inverted: true)))
        }, eq: StereoEQ(linked: TestProfiles.speakers), start: ChannelAlignment(left: ChannelTrim(delayMS: 0.5)))
        print("[t43] click ratio: delay \(delay), polarity \(polarity), level \(level), delay+polarity through EQ \(delayEQ)")
        XCTAssertLessThanOrEqual(delay, 1.1)
        XCTAssertLessThanOrEqual(polarity, 1.1)
        XCTAssertLessThanOrEqual(level, 1.1)
        XCTAssertLessThanOrEqual(delayEQ, 1.1)
    }

    // MARK: Bypass

    /// Level-matched bypass keeps delay and polarity and includes the level trim in its gain; bit-transparent bypass
    /// outputs the raw input exactly.
    func testBypassKeepsDelayAndPolarityWhenLevelMatched() throws {
        let x = [noise(20_000, seed: 11), noise(20_000, seed: 12)]
        let a = ChannelAlignment(left: ChannelTrim(delayMS: 1), right: ChannelTrim(inverted: true))
        let r = renderer(transition: 0)
        try r.setEQ(nil, alignment: a, immediate: true)
        r.setBypass(true)
        let y = render(r, x, block: 512)
        XCTAssertEqual(Array(y[0][48...]), Array(x[0][..<(20_000 - 48)]), "matched bypass: delay kept")
        // transition 0 = a one-frame step per ramp: the signed gain needs 2 frames to go from +1 through 0 to −1.
        XCTAssertEqual(Array(y[1][2...]), Array(x[1].map { -$0 }[2...]), "matched bypass: polarity kept")

        let t = renderer(transition: 0, mode: .bitTransparent)
        try t.setEQ(nil, alignment: a, immediate: true)
        t.setBypass(true)
        XCTAssertEqual(render(t, x, block: 512), x, "bit-transparent bypass: raw input")

        let lv = renderer()
        try lv.setEQ(StereoEQ(linked: EQSettings(preampDB: -4)),
                     alignment: ChannelAlignment(left: ChannelTrim(levelDB: -3), right: ChannelTrim(levelDB: 1)), immediate: true)
        XCTAssertEqual(lv.bypassGainDB(channel: 0), -8, accuracy: 1e-9)   // −4 preamp − 3 trim − 1 offset
        XCTAssertEqual(lv.bypassGainDB(channel: 1), -4, accuracy: 1e-9)
    }

    /// On vs level-matched bypass stay matched per channel with a level trim (pink-ish noise RMS within 0.5 dB).
    func testOnAndMatchedBypassStayMatchedWithTrim() throws {
        func rms(_ bypassed: Bool) throws -> [Double] {
            let r = renderer()
            try r.setEQ(StereoEQ(linked: T31LevelMatchedBypassTests.minus7),
                        alignment: ChannelAlignment(left: ChannelTrim(levelDB: -4, delayMS: 2), right: ChannelTrim(levelDB: 2)), immediate: true)
            r.setBypass(bypassed)
            let x = T31LevelMatchedBypassTests.pink(96_000, seed: 13)
            let y = render(r, [x, x], block: 512)
            return y.map { T31LevelMatchedBypassTests.rmsDB($0[48_000...]) }
        }
        let on = try rms(false), off = try rms(true)
        print("[t43] on \(on), matched bypass \(off)")
        for c in 0..<2 { XCTAssertLessThan(abs(on[c] - off[c]), 0.5, "channel \(c)") }
        XCTAssertEqual(on[0] - on[1], -6, accuracy: 0.05, "balance = trims")
    }

    /// Switching the bypass mode while bypassed with a delay ramps between aligned and raw dry (no click) and ends exact.
    func testModeSwitchWhileBypassedWithDelay() throws {
        let r = renderer(transition: 0.02)
        try r.setEQ(nil, alignment: ChannelAlignment(left: ChannelTrim(delayMS: 3)), immediate: true)
        r.setBypass(true)
        let x = twoTones(48_000)
        _ = render(r, [Array(x[..<12_000]), Array(x[..<12_000])], block: 256)
        r.setBypassMode(.bitTransparent)
        let y = render(r, [Array(x[12_000...]), Array(x[12_000...])], block: 256)
        let steady = DSPCheck.maxSecondDifference(y[0], 12_000..<36_000)
        let during = DSPCheck.maxSecondDifference(y[0], 0..<2_000)
        XCTAssertLessThanOrEqual(during / steady, 1.1)
        XCTAssertEqual(Array(y[0][2_000...]), Array(x[14_000...]), "transparent: raw once the ramp has finished")
    }

    // MARK: Engine and lanes

    /// A profile's alignment reaches the renderer through `apply(profile:)` and the lanes through `setPairs`; the
    /// engine's renderer latency is the largest delay.
    func testProfilesCarryAlignmentIntoEngineAndLanes() throws {
        var p = Profile(name: "Desk", preampDB: -3)
        p.alignment = ChannelAlignment(left: ChannelTrim(delayMS: 0.5), right: ChannelTrim(inverted: true))
        let engine = CorrectionEngine(configuration: .init(output: .device(uid: "none"), source: .processes(pids: [], deviceUID: nil)))
        try engine.apply(profile: p)
        XCTAssertEqual(engine.renderer.alignment, p.alignment)
        XCTAssertEqual(engine.renderer.latencyFrames, 24)
        engine.setPairs([.init(channels: [2, 3], profile: p)])
        XCTAssertEqual(engine.pairRenderer(channels: [2, 3])?.alignment, p.alignment)
        try engine.apply(eq: nil, alignment: .none)
        XCTAssertEqual(engine.renderer.latencyFrames, 0)
        // T35 composition keeps the alignment.
        p.trims = ToneTrims(bassDB: 3)
        XCTAssertEqual(p.trimsAppliedForExport.alignment, p.alignment)
    }

    /// A pair lane with an alignment renders it through the IO cycle: delayed / inverted bit-exact on its channels,
    /// main pair untouched.
    func testPairLaneAlignmentThroughIOCycle() throws {
        let frames = 512, cycles = 20
        let main = EQRenderer()
        let lane = renderer()
        try lane.setEQ(nil, alignment: ChannelAlignment(left: ChannelTrim(delayMS: 1), right: ChannelTrim(inverted: true)), immediate: true)
        let b = T25PairRenderTests.Buffers(frames: frames, outChannels: 4)
        let (keep, body) = CorrectionEngine.makeIOCycleBody(renderer: main, outputChannels: [0, 1], sampleRate: 48_000,
                                                            tapFirstChannel: 2, tapChannelCount: 2,
                                                            additionalPairs: [(lane, [2, 3])], pairInputs: [.mainMix])
        let x = noise(frames * cycles, seed: 14)
        var out = [[Float]](repeating: [], count: 4)
        for k in 0..<cycles {
            for i in 0..<frames { b.tap[2 * i] = x[k * frames + i]; b.tap[2 * i + 1] = x[k * frames + i] }
            body(b.inABL.unsafePointer, b.outABL.unsafeMutablePointer, frames)
            for c in 0..<4 { out[c] += b.channel(c) }
        }
        withExtendedLifetime(keep) {}
        XCTAssertEqual(out[0], x); XCTAssertEqual(out[1], x)
        XCTAssertEqual(Array(out[2][48...]), Array(x[..<(x.count - 48)]))
        XCTAssertEqual(out[3], x.map { -$0 })
    }

    // MARK: Realtime safety

    /// Processing while another thread changes delays, polarity, levels, bypass and mode allocates nothing.
    func testAlignmentChangesAreRealtimeSafe() throws {
        let probe = RuntimeProbe.shared
        try XCTSkipUnless(probe.available, "Swift runtime instrumentation hooks not found")
        let r = renderer()
        let frames = 512
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames)
        buf.initialize(repeating: 0.01, count: 2 * frames)
        defer { buf.deallocate() }
        let ptrs = UnsafeMutablePointer<EQChannelPointer>.allocate(capacity: 2)
        defer { ptrs.deallocate() }
        ptrs[0] = EQChannelPointer(base: buf, stride: 2); ptrs[1] = EQChannelPointer(base: buf + 1, stride: 2)
        r.process(inputs: ptrs, inputCount: 2, outputs: ptrs, outputCount: 2, frameCount: frames)
        let stop = ManagedFlag()
        let controller = Thread {
            var k = 0
            while !stop.isSet {
                k += 1
                let a = ChannelAlignment(left: ChannelTrim(levelDB: Double(k % 7) - 3, delayMS: Double(k % 11)),
                                         right: ChannelTrim(delayMS: Double(k % 5) * 0.37, inverted: k % 2 == 0))
                try? r.setEQ(StereoEQ(linked: k % 3 == 0 ? TestProfiles.speakers : TestProfiles.tenBand), alignment: a)
                r.setBypass(k % 4 == 0)
                r.setBypassMode(k % 6 < 3 ? .levelMatched : .bitTransparent)
                usleep(300)
            }
        }
        controller.start()
        let counts = probe.measure {
            for _ in 0..<2_000 {
                r.process(inputs: ptrs, inputCount: 2, outputs: ptrs, outputCount: 2, frameCount: frames)
                for i in 0..<(2 * frames) where abs(buf[i]) > 0.5 { buf[i] *= 0.1 }
            }
        }
        stop.set()
        while controller.isExecuting { usleep(1_000) }
        print("[t43 rt-safety] allocs \(counts.allocs), retains \(counts.retains), releases \(counts.releases); swaps \(r.statistics().programSwaps)")
        XCTAssertGreaterThan(r.statistics().programSwaps, 20)
        XCTAssertEqual(counts.allocs, 0)
        if EngineTestEnv.isOptimized {
            XCTAssertEqual(counts.retains, 0)
            XCTAssertEqual(counts.releases, 0)
        }
    }
}

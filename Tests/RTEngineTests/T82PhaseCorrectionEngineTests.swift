import Foundation
import RTCore
import RTEngine
import RTProfile
import XCTest

/// T82: the opt-in phase-correction FIR in `EQRenderer` — off path unchanged, latency, response, bypass, swaps,
/// realtime safety and cost.
final class T82PhaseCorrectionEngineTests: XCTestCase {

    // MARK: Helpers

    /// A smooth low-frequency correction shaped like a real one: a full turn (`peak`°) below 40 Hz falling to 0 at
    /// `top` (a whole number of turns at the bottom, as an all-pass leaves it).
    static func curve(peak: Double = 360, top: Double = 400) -> PhaseCorrection.Curve {
        var f: [Double] = [], p: [Double] = []
        var x = 40.0
        while x < top { f.append(x); x *= pow(2, 1.0 / 12) }
        f.append(top)
        for v in f {
            let t = log(top / v) / log(top / 40)          // 1 at 40 Hz … 0 at the top
            p.append(peak * t * t * (3 - 2 * t))
        }
        return PhaseCorrection.Curve(frequencies: f, phaseDeg: p)
    }

    static func correction(latencyMS: Double = 16, stereo: Bool = false) -> PhaseCorrection {
        PhaseCorrection(latencyMS: latencyMS, left: curve(), right: stereo ? curve(peak: -360, top: 300) : nil)
    }

    private func renderer(phaseTaps: Int, limiter: Bool = false, mode: EQRenderer.BypassMode = .levelMatched,
                          rate: Double = 48_000) -> EQRenderer {
        var cfg = EQRenderer.Configuration(maxChannels: 2, bypassMode: mode, maxPhaseTaps: phaseTaps)
        cfg.limiter.enabled = limiter
        return EQRenderer(configuration: cfg, sampleRate: rate)
    }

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

    private func stereoNoise(_ n: Int) -> [[Float]] {
        var a = Noise(seed: 11), b = Noise(seed: 12)
        return [a.block(n, amplitude: 0.2), b.block(n, amplitude: 0.2)]
    }

    private func bits(_ x: [[Float]]) -> [[UInt32]] { x.map { $0.map(\.bitPattern) } }

    /// Phase (degrees, `latency` samples removed, wrapped to ±180) and magnitude (dB) of `ir` at `f`.
    private func response(_ ir: [Float], at f: Double, latency: Int, rate: Double = 48_000) -> (db: Double, deg: Double) {
        let w = 2 * Double.pi * f / rate
        var re = 0.0, im = 0.0
        for (n, v) in ir.enumerated() where v != 0 {
            let a = w * Double(n - latency)
            re += Double(v) * cos(a); im -= Double(v) * sin(a)
        }
        return (10 * log10(re * re + im * im), atan2(im, re) * 180 / .pi)
    }

    private func wrap(_ d: Double) -> Double { var x = d.truncatingRemainder(dividingBy: 360); if x > 180 { x -= 360 }; if x < -180 { x += 360 }; return x }

    private var profileWithEQ: Profile {
        var p = Profile(name: "Desk", preampDB: -4)
        p.filters = TestProfiles.speakers.filters
        p.alignment = ChannelAlignment(left: ChannelTrim(delayMS: 0.5), right: ChannelTrim(levelDB: -1))
        return p
    }

    // MARK: Off path

    /// The path is off by default: a renderer with phase capacity but no correction — and one whose profile carries
    /// a disabled correction — produces the same bits as a renderer without the feature, for a profile with EQ and
    /// alignment, across a program swap and a bypass toggle, at odd block sizes.
    func testOffPathIsBitIdentical() throws {
        let input = stereoNoise(48_000)
        var disabled = profileWithEQ
        disabled.phaseCorrection = Self.correction()
        disabled.phaseCorrection?.enabled = false
        XCTAssertNil(disabled.activePhaseCorrection)

        func run(_ r: EQRenderer, _ p: Profile) throws -> [[Float]] {
            try r.setProfile(p, immediate: true)
            var out = render(r, input.map { Array($0[0..<16_000]) }, block: 441)
            var q = p; q.preampDB = -7
            try r.setProfile(q)                                   // crossfaded swap
            let mid = render(r, input.map { Array($0[16_000..<32_000]) }, block: 512)
            r.setBypass(true)
            let end = render(r, input.map { Array($0[32_000..<48_000]) }, block: 97)
            for c in 0..<2 { out[c] += mid[c] + end[c] }
            return out
        }
        let reference = try run(renderer(phaseTaps: 0, limiter: true), profileWithEQ)
        let capable = try run(renderer(phaseTaps: EQRenderer.Configuration.enginePhaseTaps, limiter: true), profileWithEQ)
        let off = try run(renderer(phaseTaps: EQRenderer.Configuration.enginePhaseTaps, limiter: true), disabled)
        XCTAssertEqual(bits(capable), bits(reference))
        XCTAssertEqual(bits(off), bits(reference))
        XCTAssertGreaterThan(reference[0].map(abs).max() ?? 0, 0.01)
    }

    /// A flat program in a phase-capable renderer is still a bit-exact pass-through with no latency.
    func testFlatStaysBitExactWithCapacity() throws {
        let r = renderer(phaseTaps: EQRenderer.Configuration.enginePhaseTaps)
        let input = stereoNoise(8_000)
        XCTAssertEqual(bits(render(r, input, block: 333)), bits(input))
        XCTAssertEqual(r.latencyFrames, 0)
        XCTAssertEqual(r.phaseLatencyFrames, 0)
    }

    /// Sidetone / passthrough renderers are created with the default configuration: they ignore a profile's phase
    /// correction entirely (same bits as the profile without it, no latency) and say why.
    func testDefaultRendererNeverRunsPhaseCorrection() throws {
        XCTAssertEqual(EQRenderer.Configuration().maxPhaseTaps, 0)
        var p = profileWithEQ
        let plain = EQRenderer(), withPhase = EQRenderer()
        try plain.setProfile(p, immediate: true)
        p.phaseCorrection = Self.correction()
        XCTAssertNotNil(p.activePhaseCorrection)
        try withPhase.setProfile(p, immediate: true)
        let input = stereoNoise(12_000)
        XCTAssertEqual(bits(render(withPhase, input, block: 256)), bits(render(plain, input, block: 256)))
        XCTAssertEqual(withPhase.phaseLatencyFrames, 0)
        XCTAssertEqual(withPhase.latencyFrames, plain.latencyFrames)
        XCTAssertEqual(withPhase.phaseCorrectionSkippedReason, "this audio path does not run phase correction")
        XCTAssertNil(plain.phaseCorrectionSkippedReason)
    }

    // MARK: On path

    /// The rendered impulse response is an all-pass with the stored phase, centred on the reported latency.
    func testRenderedResponseMatchesCurveAndLatency() throws {
        let pc = Self.correction(latencyMS: 20, stereo: true)
        let r = renderer(phaseTaps: EQRenderer.Configuration.enginePhaseTaps)
        try r.setEQ(nil, phase: pc, immediate: true)
        let d = pc.latencySamples(sampleRate: 48_000)
        XCTAssertEqual(d, 960)
        XCTAssertEqual(r.phaseLatencyFrames, d)
        XCTAssertEqual(r.latencyFrames, d)
        XCTAssertNil(r.phaseCorrectionSkippedReason)

        var imp = [[Float]](repeating: [Float](repeating: 0, count: 8_192), count: 2)
        imp[0][0] = 0.5; imp[1][0] = 0.5
        let out = render(r, imp, block: 500).map { $0.map { $0 * 2 } }
        // The renderer plays exactly the designed taps.
        for (c, side) in [AudioChannel.left, .right].enumerated() {
            let taps = pc.taps(for: side, sampleRate: 48_000)
            XCTAssertEqual(taps.count, 2 * d + 1)
            var worst: Float = 0
            for i in 0..<out[c].count { worst = max(worst, abs(out[c][i] - (i < taps.count ? taps[i] : 0))) }
            XCTAssertLessThan(worst, 1e-6)
        }
        var worstDB = 0.0, worstDeg = 0.0
        for (c, side) in [AudioChannel.left, .right].enumerated() {
            let cv = pc.curve(for: side)
            var f = 20.0
            while f < 20_000 {
                let m = response(out[c], at: f, latency: d)
                worstDB = max(worstDB, abs(m.db))
                if f >= 30 {
                    let want = PhaseFIR.phaseDeg(at: f, frequencies: cv.frequencies, phaseDeg: cv.phaseDeg)
                    worstDeg = max(worstDeg, abs(wrap(m.deg - want)))
                }
                f *= pow(2, 1.0 / 6)
            }
        }
        print(String(format: "[t82] rendered all-pass: worst magnitude error %.3f dB, worst phase error %.2f° (20 ms latency)", worstDB, worstDeg))
        // This hand-made curve is steeper than the fitter accepts (it holds its own fits to 0.3 dB / 15°), so the
        // design's truncation ripple is larger here; the engine itself adds nothing (taps match above).
        XCTAssertLessThan(worstDB, 0.6)
        XCTAssertLessThan(worstDeg, 10)
        // The two channels really differ (right curve has the opposite sign).
        XCTAssertGreaterThan(abs(wrap(response(out[0], at: 60, latency: d).deg - response(out[1], at: 60, latency: d).deg)), 60)
    }

    /// With EQ and alignment the result is the phase FIR followed by the same cascade: equal to convolving the input
    /// first and rendering without phase, delayed by nothing extra.
    func testPhasePrecedesTheUnchangedCascade() throws {
        let pc = Self.correction()
        let d = pc.latencySamples(sampleRate: 48_000)
        let taps = pc.taps(for: .left, sampleRate: 48_000)
        let input = stereoNoise(20_000)
        let on = renderer(phaseTaps: EQRenderer.Configuration.enginePhaseTaps)
        var p = profileWithEQ
        p.phaseCorrection = pc
        try on.setProfile(p, immediate: true)
        let got = render(on, input, block: 480)

        // Reference: convolve offline (output index n holds Σ taps[j]·x[n−j]), then the plain renderer.
        let pre = input.map { x -> [Float] in
            var y = [Float](repeating: 0, count: x.count)
            for n in 0..<x.count {
                var acc = 0.0
                for j in 0..<min(taps.count, n + 1) { acc += Double(taps[j]) * Double(x[n - j]) }
                y[n] = Float(acc)
            }
            return y
        }
        let plain = renderer(phaseTaps: 0)
        try plain.setProfile(profileWithEQ, immediate: true)
        let want = render(plain, pre, block: 480)
        var worst: Float = 0
        for c in 0..<2 { for i in 0..<want[c].count { worst = max(worst, abs(got[c][i] - want[c][i])) } }
        XCTAssertLessThan(worst, 2e-5)
        XCTAssertEqual(on.latencyFrames, d + 24)   // 0.5 ms alignment delay on the left + the phase latency
    }

    /// Level-matched bypass keeps the latency (dry delayed by it, exact samples); bit-transparent bypass is raw.
    func testBypassModes() throws {
        let pc = Self.correction()
        let d = pc.latencySamples(sampleRate: 48_000)
        let input = stereoNoise(6_000)

        let matched = renderer(phaseTaps: EQRenderer.Configuration.enginePhaseTaps)
        try matched.setEQ(nil, phase: pc, immediate: true)
        matched.setBypass(true)
        _ = render(matched, stereoNoise(4_800), block: 512)     // let the bypass fade finish
        _ = render(matched, [[Float]](repeating: [Float](repeating: 0, count: 2_000), count: 2), block: 512)
        let out = render(matched, input, block: 512)
        for c in 0..<2 { XCTAssertEqual(Array(out[c][d...]).map(\.bitPattern), Array(input[c][..<(input[c].count - d)]).map(\.bitPattern)) }

        let raw = renderer(phaseTaps: EQRenderer.Configuration.enginePhaseTaps, mode: .bitTransparent)
        try raw.setEQ(nil, phase: pc, immediate: true)
        raw.setBypass(true)
        _ = render(raw, stereoNoise(4_800), block: 512)
        XCTAssertEqual(bits(render(raw, input, block: 512)), bits(input))
    }

    /// Not applied above 96 kHz or when the filter would not fit; the reason is reported and no latency is added.
    func testSkippedWithReason() throws {
        let hi = renderer(phaseTaps: EQRenderer.Configuration.enginePhaseTaps, rate: 192_000)
        try hi.setEQ(nil, phase: Self.correction(), immediate: true)
        XCTAssertEqual(hi.phaseLatencyFrames, 0)
        XCTAssertEqual(hi.latencyFrames, 0)
        XCTAssertNotNil(hi.phaseCorrectionSkippedReason)
        XCTAssertTrue(hi.phaseCorrectionSkippedReason?.contains("96 kHz") ?? false)
        let input = stereoNoise(4_000)
        XCTAssertEqual(bits(render(hi, input, block: 256)), bits(input))
        try hi.setSampleRate(96_000)
        XCTAssertNil(hi.phaseCorrectionSkippedReason)
        XCTAssertEqual(hi.phaseLatencyFrames, 1_536)

        let small = renderer(phaseTaps: 512)
        try small.setEQ(nil, phase: Self.correction(), immediate: true)
        XCTAssertEqual(small.phaseLatencyFrames, 0)
        XCTAssertTrue(small.phaseCorrectionSkippedReason?.contains("longer filter") ?? false)
        try small.setEQ(nil, phase: Self.correction(latencyMS: 4), immediate: true)
        XCTAssertNil(small.phaseCorrectionSkippedReason)
        XCTAssertEqual(small.phaseLatencyFrames, 192)
    }

    /// SB3 × T82: a bass-managed program never runs the phase FIR (it was fitted without the crossover) and says why;
    /// dropping the subwoofers brings the correction back.
    func testNotAppliedWithSubwoofers() throws {
        var cfg = EQRenderer.Configuration(maxChannels: 4, maxPhaseTaps: EQRenderer.Configuration.enginePhaseTaps)
        cfg.limiter.enabled = false
        let r = EQRenderer(configuration: cfg, sampleRate: 48_000)
        let bass = BassManagement(crossover: Crossover(frequency: 80, slope: .lr4), highPassMains: true,
                                  subwoofers: [Subwoofer(outputChannel: 2)])
        try r.setEQ(channels: [], phase: Self.correction(), bassManagement: bass, immediate: true)
        XCTAssertEqual(r.phaseLatencyFrames, 0)
        XCTAssertEqual(r.latencyFrames, 0)
        XCTAssertTrue(r.phaseCorrectionSkippedReason?.contains("subwoofers") ?? false)
        try r.setEQ(channels: [], phase: Self.correction(), immediate: true)
        XCTAssertNil(r.phaseCorrectionSkippedReason)
        XCTAssertEqual(r.phaseLatencyFrames, 768)
    }

    /// Engine wiring: the correction engine's main and lane renderers hold the path and report its latency.
    func testCorrectionEngineAppliesAndReportsLatency() throws {
        var p = Profile(name: "Desk", preampDB: -3)
        p.phaseCorrection = Self.correction()
        let engine = CorrectionEngine(configuration: .init(output: .device(uid: "none"), source: .processes(pids: [], deviceUID: nil)))
        XCTAssertEqual(engine.configuration.renderer.maxPhaseTaps, EQRenderer.Configuration.enginePhaseTaps)
        try engine.apply(profile: p)
        XCTAssertEqual(engine.renderer.phaseLatencyFrames, 768)
        XCTAssertEqual(engine.renderer.latencyFrames, 768)
        XCTAssertNil(engine.status.phaseCorrectionSkipped)
        engine.setPairs([.init(channels: [2, 3], profile: p)])
        XCTAssertEqual(engine.pairRenderer(channels: [2, 3])?.phaseLatencyFrames, 768)
        p.phaseCorrection?.enabled = false
        try engine.apply(profile: p)
        XCTAssertEqual(engine.renderer.latencyFrames, 0)
        XCTAssertEqual(CorrectionEngine.LatencyEstimate(ioDeltaFrames: 100, bufferFrames: 512, rendererFrames: 768, phaseFrames: 768).addedFrames, 868)
    }

    // MARK: Swaps, realtime safety, cost

    /// Turning the correction on and off under a tone is a crossfade, not a step.
    func testTogglingIsClickFree() throws {
        let r = renderer(phaseTaps: EQRenderer.Configuration.enginePhaseTaps)
        let n = 48_000
        let tone: [Float] = (0..<n).map { i in
            let t = Double(i) / 48_000
            return 0.4 * Float(0.6 * sin(2 * .pi * 1_000 * t) + 0.4 * sin(2 * .pi * 97 * t))
        }
        let first = render(r, [Array(tone[0..<12_000]), Array(tone[0..<12_000])], block: 512)
        try r.setEQ(nil, phase: Self.correction())
        let second = render(r, [Array(tone[12_000..<30_000]), Array(tone[12_000..<30_000])], block: 512)
        try r.setEQ(nil)
        let third = render(r, [Array(tone[30_000..<n]), Array(tone[30_000..<n])], block: 512)
        let y = first[0] + second[0] + third[0]
        let steady = DSPCheck.maxSecondDifference(y, 2_000..<11_000)
        let on = DSPCheck.maxSecondDifference(y, 11_900..<16_000)
        let off = DSPCheck.maxSecondDifference(y, 29_900..<34_000)
        print("[t82] click ratio: on \(on / steady), off \(off / steady)")
        XCTAssertLessThanOrEqual(on / steady, 1.1)
        XCTAssertLessThanOrEqual(off / steady, 1.1)
        XCTAssertGreaterThanOrEqual(r.statistics().programSwaps, 2)
    }

    /// No Swift allocation or ARC traffic on the audio thread with the FIR running while another thread swaps
    /// phase corrections in and out.
    func testProcessWithPhaseIsRealtimeSafe() throws {
        let probe = RuntimeProbe.shared
        try XCTSkipUnless(probe.available, "Swift runtime instrumentation hooks not found")
        let r = renderer(phaseTaps: EQRenderer.Configuration.enginePhaseTaps, limiter: true)
        try r.setEQ(StereoEQ(linked: TestProfiles.tenBand), phase: Self.correction(), immediate: true)
        let frames = 512
        let data = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames)
        var rng = Noise(seed: 5)
        let ptrs = UnsafeMutablePointer<EQChannelPointer>.allocate(capacity: 2)
        defer { data.deallocate(); ptrs.deallocate() }
        for c in 0..<2 { ptrs[c] = EQChannelPointer(base: data + c, stride: 2) }
        for i in 0..<(2 * frames) { data[i] = rng.next() * 0.05 }
        let fill = Array(UnsafeBufferPointer(start: data, count: 2 * frames))
        r.process(inputs: ptrs, inputCount: 2, outputs: ptrs, outputCount: 2, frameCount: frames)

        let stop = UnsafeMutablePointer<Int>.allocate(capacity: 1); stop.initialize(to: 0)
        defer { stop.deallocate() }
        let a = Self.correction(), b = Self.correction(latencyMS: 10, stereo: true)
        let control = Thread {
            var k = 0
            while stop.pointee == 0 {
                try? r.setEQ(StereoEQ(linked: TestProfiles.speakers), phase: k % 3 == 0 ? nil : (k % 3 == 1 ? a : b))
                k += 1
                usleep(400)
            }
        }
        control.start()
        let counts = fill.withUnsafeBufferPointer { src in
            probe.measure {
                for _ in 0..<3_000 {
                    data.update(from: src.baseAddress!, count: 2 * frames)
                    r.process(inputs: ptrs, inputCount: 2, outputs: ptrs, outputCount: 2, frameCount: frames)
                }
            }
        }
        stop.pointee = 1
        while !control.isFinished { usleep(1_000) }
        let st = r.statistics()
        print("[t82] process with phase FIR ×3000: swift allocs \(counts.allocs), retains \(counts.retains), releases \(counts.releases); swaps \(st.programSwaps)")
        XCTAssertGreaterThan(st.programSwaps, 10)
        XCTAssertEqual(counts.allocs, 0)
        XCTAssertEqual(counts.retains, 0)
        XCTAssertEqual(counts.releases, 0)
    }

    /// Cost of the longest filter the engine holds at 48 kHz (20 ms latency, 1921 taps), stereo, 512 frames.
    func testPerformanceOfLongestPhaseFilter() throws {
        let r = renderer(phaseTaps: EQRenderer.Configuration.enginePhaseTaps, limiter: true)
        try r.setEQ(StereoEQ(linked: TestProfiles.tenBand), phase: Self.correction(latencyMS: 20), immediate: true)
        let frames = 512
        let data = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames)
        let ptrs = UnsafeMutablePointer<EQChannelPointer>.allocate(capacity: 2)
        defer { data.deallocate(); ptrs.deallocate() }
        var rng = Noise(seed: 9)
        for i in 0..<(2 * frames) { data[i] = rng.next() * 0.05 }
        let fill = Array(UnsafeBufferPointer(start: data, count: 2 * frames))
        for c in 0..<2 { ptrs[c] = EQChannelPointer(base: data + c, stride: 2) }
        func run(_ n: Int) -> Double {
            let t0 = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<n {
                fill.withUnsafeBufferPointer { data.update(from: $0.baseAddress!, count: 2 * frames) }
                r.process(inputs: ptrs, inputCount: 2, outputs: ptrs, outputCount: 2, frameCount: frames)
            }
            return Double(DispatchTime.now().uptimeNanoseconds - t0) / Double(n)
        }
        _ = run(100)
        let ns = run(1_000)
        let period = Double(frames) / 48_000 * 1e9
        print(String(format: "[t82] 1921-tap stereo phase FIR + 10 biquads, 512 frames: %.1f µs per callback = %.2f %% of the buffer period (%@ build)",
                     ns / 1_000, ns / period * 100, EngineTestEnv.isOptimized ? "release" : "debug"))
        XCTAssertLessThan(ns / period, (EngineTestEnv.isOptimized ? 0.05 : 0.25) * EngineTestEnv.wallClockSlack)
    }
}

import MPCore
import MPEngine
import MPProfile
import XCTest

/// Offline: the renderer applies exactly the response `FilterCascade` predicts.
final class EQRendererAccuracyTests: XCTestCase {
    let fs = 48_000.0
    let irLength = 1 << 16

    private func renderer(_ eq: StereoEQ?, rate: Double = 48_000, limiter: Bool = true) throws -> EQRenderer {
        var cfg = EQRenderer.Configuration()
        cfg.limiter.enabled = limiter
        let r = EQRenderer(configuration: cfg, sampleRate: rate)
        try r.setEQ(eq, immediate: true)
        return r
    }

    func testTransferFunctionMatchesAnalyticForSeveralProfiles() throws {
        for (name, eq) in [("speakers", TestProfiles.speakers), ("tenBand", TestProfiles.tenBand),
                           ("bandLimit", TestProfiles.bandLimit)] {
            let r = try renderer(StereoEQ(linked: eq))
            let irs = DSPCheck.impulseResponses(r, channels: 2, length: irLength)
            for c in 0..<2 {
                let (err, at) = DSPCheck.maxError(ir: irs[c], eq: eq, sampleRate: fs)
                print("[accuracy] \(name) ch\(c): max |error| \(String(format: "%.2e", err)) dB at \(Int(at)) Hz")
                XCTAssertLessThan(err, 0.05, "\(name) ch\(c) at \(at) Hz")
            }
            XCTAssertEqual(r.statistics().limitedFrames, 0, "limiter must not touch the measurement")
        }
    }

    func testPerChannelOverridesAreHonoured() throws {
        // Via StereoEQ…
        let r = try renderer(StereoEQ(left: TestProfiles.speakers, right: TestProfiles.headphonesRight))
        let irs = DSPCheck.impulseResponses(r, channels: 3, length: irLength)
        XCTAssertLessThan(DSPCheck.maxError(ir: irs[0], eq: TestProfiles.speakers, sampleRate: fs).err, 0.05)
        XCTAssertLessThan(DSPCheck.maxError(ir: irs[1], eq: TestProfiles.headphonesRight, sampleRate: fs).err, 0.05)
        XCTAssertLessThan(DSPCheck.maxError(ir: irs[2], eq: TestProfiles.headphonesRight, sampleRate: fs).err, 0.05,
                          "channels beyond the program reuse the last channel's EQ")
        // …and via a Profile with a right-channel override.
        let p = Profile(name: "override", filters: TestProfiles.speakers.filters, preampDB: TestProfiles.speakers.preampDB,
                        channelOverrides: ChannelOverrides(right: TestProfiles.tenBand))
        let r2 = EQRenderer()
        try r2.setProfile(p, immediate: true)
        XCTAssertEqual(r2.activeProfileID, p.id)
        let irs2 = DSPCheck.impulseResponses(r2, channels: 2, length: irLength)
        XCTAssertLessThan(DSPCheck.maxError(ir: irs2[0], eq: TestProfiles.speakers, sampleRate: fs).err, 0.05)
        XCTAssertLessThan(DSPCheck.maxError(ir: irs2[1], eq: TestProfiles.tenBand, sampleRate: fs).err, 0.05)
    }

    /// White noise through the renderer equals MPCore's independent `BiquadProcessor` sample for sample.
    func testWhiteNoiseMatchesReferenceProcessor() throws {
        let eq = TestProfiles.tenBand
        let r = try renderer(StereoEQ(linked: eq), limiter: false)
        var rng = Noise()
        let input = rng.block(1 << 15, amplitude: 0.1)
        var bufs = [input, input]
        r.process(&bufs)
        let ref = BiquadProcessor(channelCount: 1, filters: eq.filters, preampDB: eq.preampDB, sampleRate: fs)
        var refBuf = [input]
        ref.process(&refBuf)
        var maxDiff: Float = 0
        for i in 0..<input.count { maxDiff = max(maxDiff, abs(bufs[0][i] - refBuf[0][i]), abs(bufs[1][i] - refBuf[0][i])) }
        print("[accuracy] noise vs BiquadProcessor max |diff| = \(maxDiff)")
        XCTAssertLessThan(maxDiff, 1e-6)
    }

    func testBypassIsBitTransparent() throws {
        let r = try renderer(StereoEQ(linked: TestProfiles.speakers))
        r.setBypassMode(.bitTransparent)   // T31: the default is level-matched
        r.setBypass(true)
        var rng = Noise(seed: 7)
        var warm = [rng.block(4_800, amplitude: 0.5), rng.block(4_800, amplitude: 0.5)]
        r.process(&warm)                        // ramp (20 ms = 960 frames) completes in here
        let a = rng.block(48_000, amplitude: 0.9), b = rng.block(48_000, amplitude: 0.9)
        var bufs = [a, b]
        r.process(&bufs)
        XCTAssertEqual(bufs[0], a)
        XCTAssertEqual(bufs[1], b)
        // Even hot input above the limiter threshold passes untouched while bypassed.
        var hot = [[Float](repeating: 1.5, count: 512), [Float](repeating: -1.5, count: 512)]
        let hotCopy = hot
        r.process(&hot)
        XCTAssertEqual(hot, hotCopy)
    }

    func testPreampIsExact() throws {
        for db in [-6.0, -12.5, 3.0] {
            let r = try renderer(StereoEQ(linked: EQSettings(preampDB: db, filters: [])), limiter: false)
            var rng = Noise(seed: 3)
            let x = rng.block(10_000, amplitude: 0.3)
            var bufs = [x]
            r.process(&bufs)
            let g = Float(pow(10, db / 20))
            XCTAssertEqual(bufs[0], x.map { $0 * g }, "preamp \(db) dB")
        }
    }

    func testSampleRateChangeRebuildsCoefficients() throws {
        let eq = TestProfiles.speakers
        let r = try renderer(StereoEQ(linked: eq), rate: 44_100)
        XCTAssertEqual(r.sampleRate, 44_100)
        let ir44 = DSPCheck.impulseResponses(r, channels: 1, length: irLength)[0]
        XCTAssertLessThan(DSPCheck.maxError(ir: ir44, eq: eq, sampleRate: 44_100).err, 0.05)
        let swaps = r.statistics().programSwaps
        try r.setSampleRate(96_000)
        XCTAssertEqual(r.sampleRate, 96_000)
        let ir96 = DSPCheck.impulseResponses(r, channels: 1, length: irLength * 2)[0]
        let e96 = DSPCheck.maxError(ir: ir96, eq: eq, sampleRate: 96_000)
        print("[accuracy] after 44.1k→96k: max |error| \(e96.err) dB")
        XCTAssertLessThan(e96.err, 0.05)
        XCTAssertGreaterThan(r.statistics().programSwaps, swaps)
        // Using the stale 44.1 kHz coefficients at 96 kHz would put the 1 kHz peak at ~460 Hz — far outside tolerance.
        XCTAssertGreaterThan(DSPCheck.maxError(ir: ir96, eq: eq, sampleRate: 44_100).err, 1)
        XCTAssertThrowsError(try r.setSampleRate(0))
    }

    func testSliceBoundariesDoNotChangeOutput() throws {
        var cfg = EQRenderer.Configuration()
        cfg.maxFramesPerSlice = 256
        let a = EQRenderer(configuration: cfg), b = EQRenderer(configuration: cfg)
        try a.setEQ(StereoEQ(linked: TestProfiles.tenBand), immediate: true)
        try b.setEQ(StereoEQ(linked: TestProfiles.tenBand), immediate: true)
        var rng = Noise(seed: 11)
        let x = rng.block(5_000, amplitude: 0.2)
        var whole = [x]
        a.process(&whole)                                   // one 5000-frame call, 20 internal slices
        var pieces: [Float] = []
        var i = 0
        for n in [1, 97, 512, 13, 1000, 377] + Array(repeating: 100, count: 30) where i < x.count {
            var chunk = [Array(x[i..<min(x.count, i + n)])]
            b.process(&chunk)
            pieces += chunk[0]
            i += n
        }
        if i < x.count { var rest = [Array(x[i...])]; b.process(&rest); pieces += rest[0] }
        XCTAssertEqual(whole[0], pieces)
    }

    func testChannelMapping() throws {
        let r = try renderer(nil)
        // mono in → stereo out duplicates
        let x: [Float] = (0..<64).map { Float($0) / 100 }
        let src = UnsafeMutablePointer<Float>.allocate(capacity: 64); src.initialize(from: x, count: 64)
        let l = UnsafeMutablePointer<Float>.allocate(capacity: 64), rr = UnsafeMutablePointer<Float>.allocate(capacity: 64)
        defer { src.deallocate(); l.deallocate(); rr.deallocate() }
        var ins = [EQChannelPointer(base: src)]
        var outs = [EQChannelPointer(base: l), EQChannelPointer(base: rr)]
        r.process(inputs: &ins, inputCount: 1, outputs: &outs, outputCount: 2, frameCount: 64)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: l, count: 64)), x)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: rr, count: 64)), x)
        // stereo in → mono out averages; interleaved input (stride 2)
        let inter = UnsafeMutablePointer<Float>.allocate(capacity: 128); defer { inter.deallocate() }
        for i in 0..<64 { inter[2 * i] = 0.5; inter[2 * i + 1] = -0.25 }
        var ins2 = [EQChannelPointer(base: inter, stride: 2), EQChannelPointer(base: inter + 1, stride: 2)]
        var outs2 = [EQChannelPointer(base: l)]
        r.process(inputs: &ins2, inputCount: 2, outputs: &outs2, outputCount: 1, frameCount: 64)
        XCTAssertTrue(UnsafeBufferPointer(start: l, count: 64).allSatisfy { $0 == 0.125 })
    }

    func testRejectsInvalidPrograms() {
        let r = EQRenderer(configuration: .init(maxSections: 4))
        let many = EQSettings(filters: (0..<5).map { PEQFilter(frequency: 100 * Double($0 + 1), gainDB: 1, q: 1) })
        XCTAssertThrowsError(try r.setEQ(StereoEQ(linked: many))) { e in
            XCTAssertEqual(e as? EQRenderer.ConfigurationError, .tooManySections(channel: 0, count: 5, max: 4))
        }
        XCTAssertThrowsError(try r.setEQ(StereoEQ(linked: EQSettings(filters: [PEQFilter(frequency: .nan, gainDB: 0, q: 1)]))))
        XCTAssertNoThrow(try r.setEQ(StereoEQ(linked: EQSettings(filters: many.filters.map { var f = $0; f.enabled = false; return f }))),
                         "disabled filters don't count")
    }
}

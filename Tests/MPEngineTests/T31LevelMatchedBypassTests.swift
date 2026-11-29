import CoreAudio
@_spi(Testing) import MPEngine
import MPCore
import MPProfile
import XCTest

/// T31: level-matched bypass (default) and the explicit bit-transparent mode.
final class T31LevelMatchedBypassTests: XCTestCase {
    let fs = 48_000.0

    /// A speaker correction with a −7 dB preamp and moderate filters: room-mode cut, mid dip/boost, presence dip, air shelf.
    static let minus7 = EQSettings(preampDB: -7, filters: [
        PEQFilter(kind: .peaking, frequency: 80, gainDB: -4, q: 4),
        PEQFilter(kind: .peaking, frequency: 450, gainDB: -3, q: 2),
        PEQFilter(kind: .peaking, frequency: 1_200, gainDB: 3, q: 1.4),
        PEQFilter(kind: .peaking, frequency: 3_500, gainDB: -2, q: 2),
        PEQFilter(kind: .highShelf, frequency: 9_000, gainDB: 1.5, q: 0.707),
    ])

    /// −7 dB preamp spent on a big sub-bass boost (+6 dB at 55 Hz): outside the 200 Hz–2 kHz matching band by design.
    static let bassBoost = EQSettings(preampDB: -7, filters: [
        PEQFilter(kind: .peaking, frequency: 55, gainDB: 6, q: 1.2),
        PEQFilter(kind: .peaking, frequency: 450, gainDB: -3, q: 2),
        PEQFilter(kind: .peaking, frequency: 1_200, gainDB: 2, q: 1.4),
    ])

    /// Seeded pink noise (Paul Kellet's refined filter over white noise).
    static func pink(_ n: Int, seed: UInt64, amplitude: Float = 0.1) -> [Float] {
        var rng = Noise(seed: seed)
        var b0: Float = 0, b1: Float = 0, b2: Float = 0, b3: Float = 0, b4: Float = 0, b5: Float = 0, b6: Float = 0
        var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let w = rng.next()
            b0 = 0.99886 * b0 + w * 0.0555179; b1 = 0.99332 * b1 + w * 0.0750759
            b2 = 0.96900 * b2 + w * 0.1538520; b3 = 0.86650 * b3 + w * 0.3104856
            b4 = 0.55000 * b4 + w * 0.5329522; b5 = -0.7616 * b5 - w * 0.0168980
            out[i] = (b0 + b1 + b2 + b3 + b4 + b5 + b6 + w * 0.5362) * 0.11 * amplitude * 10
            b6 = w * 0.115926
        }
        return out
    }

    static func rmsDB(_ x: ArraySlice<Float>) -> Double {
        let s = x.reduce(0.0) { $0 + Double($1) * Double($1) }
        return 10 * log10(s / Double(x.count))
    }

    private func renderer(mode: EQRenderer.BypassMode? = nil, transition: Double = 0.02,
                          eq: EQSettings = T31LevelMatchedBypassTests.minus7) throws -> EQRenderer {
        var cfg = EQRenderer.Configuration(transitionSeconds: transition)
        cfg.limiter.enabled = false
        let r = EQRenderer(configuration: cfg, sampleRate: fs)
        if let mode { r.setBypassMode(mode) }
        try r.setEQ(StereoEQ(linked: eq), immediate: true)
        return r
    }

    /// Renders 3 s of stereo pink noise; returns RMS (dB) of the last 2 s.
    private func renderRMS(_ r: EQRenderer, seed: UInt64 = 11) -> (out: Double, input: Double) {
        let n = 3 * 48_000
        let x = Self.pink(n, seed: seed)
        var bufs = [x, x]
        r.process(&bufs)
        return (Self.rmsDB(bufs[0][48_000...]), Self.rmsDB(x[48_000...]))
    }

    func testDefaultModeIsLevelMatched() {
        XCTAssertEqual(EQRenderer().bypassMode, .levelMatched)
        XCTAssertEqual(EQRenderer.Configuration().bypassMode, .levelMatched)
        let engine = CorrectionEngine(configuration: .init(output: .device(uid: "none"), source: .processes(pids: [], deviceUID: nil)))
        XCTAssertEqual(engine.bypassMode, .levelMatched)
        XCTAssertEqual(engine.status.bypassMode, .levelMatched)
    }

    /// The acceptance criterion: on vs bypassed within 0.5 dB on pink noise for a −7 dB preamp profile.
    func testOnAndBypassedMatchWithinHalfDBOnPinkNoise() throws {
        let on = renderRMS(try renderer())
        let r = try renderer()
        r.setBypass(true)
        let off = renderRMS(r)
        let transparent = try renderer(mode: .bitTransparent)
        transparent.setBypass(true)
        let raw = renderRMS(transparent)
        let gain = r.bypassGainDB(channel: 0)
        print("[t31] pink RMS on \(on.out) dB, matched bypass \(off.out) dB (gain \(gain) dB), transparent bypass \(raw.out) dB, input \(on.input) dB")
        XCTAssertLessThan(abs(on.out - off.out), 0.5)
        XCTAssertGreaterThan(raw.out - on.out, 5, "the bias the matching removes: transparent bypass is much louder")
        XCTAssertEqual(off.out - off.input, gain, accuracy: 0.01, "bypass is a plain gain")
        XCTAssertLessThan(gain, -5)
        XCTAssertEqual(r.bypassLevelDB.count, 1)
    }

    /// Documents the limit of the 200 Hz–2 kHz rule: a large sub-bass boost raises full-band pink-noise RMS (which
    /// weights bass far more than loudness perception does), so the residual is ~1 dB there. Still far better than
    /// transparent bypass (+7 dB).
    func testLargeBassBoostResidualIsBounded() throws {
        let on = renderRMS(try renderer(eq: Self.bassBoost))
        let r = try renderer(eq: Self.bassBoost)
        r.setBypass(true)
        let off = renderRMS(r)
        print("[t31] bass-boost profile: pink RMS on \(on.out) dB, matched bypass \(off.out) dB (gain \(r.bypassGainDB()) dB), residual \(on.out - off.out) dB")
        XCTAssertLessThan(abs(on.out - off.out), 1.5)
        XCTAssertLessThan(abs(on.out - off.out), abs(on.out - on.input) - 4)
    }

    func testBitTransparentModeIsBitExact() throws {
        let r = try renderer(mode: .bitTransparent)
        XCTAssertEqual(r.bypassGainDB(), 0)
        r.setBypass(true)
        var rng = Noise(seed: 9)
        var warm = [rng.block(4_800, amplitude: 0.5), rng.block(4_800, amplitude: 0.5)]
        r.process(&warm)
        let a = rng.block(48_000, amplitude: 0.9), b = rng.block(48_000, amplitude: 0.9)
        var bufs = [a, b]
        r.process(&bufs)
        XCTAssertEqual(bufs[0], a)
        XCTAssertEqual(bufs[1], b)
        // Switching modes while bypassed ramps to the matched gain and back to bit-exact.
        r.setBypassMode(.levelMatched)
        var m = [a, b]
        r.process(&m)
        let g = Float(pow(10, r.bypassGainDB() / 20))
        XCTAssertEqual(m[0][47_000], a[47_000] * g, accuracy: 1e-6)
        r.setBypassMode(.bitTransparent)
        var w2 = [rng.block(4_800, amplitude: 0.5)]
        r.process(&w2)
        var t = [a, b]
        r.process(&t)
        XCTAssertEqual(t[0], a)
    }

    func testLevelNeverPositiveAndFlatIsTransparent() throws {
        // Positive preamp / boost-only correction → clamp at 0 dB → matched bypass is bit-exact.
        let boost = EQSettings(preampDB: 3, filters: [PEQFilter(frequency: 1_000, gainDB: 4, q: 1)])
        XCTAssertEqual(EQRenderer.levelMatchDB(boost, sampleRate: fs), 0)
        let r = EQRenderer(sampleRate: fs)
        try r.setEQ(StereoEQ(linked: boost), immediate: true)
        r.setBypass(true)
        var rng = Noise(seed: 2)
        var warm = [rng.block(4_800, amplitude: 0.3)]
        r.process(&warm)
        let x = rng.block(10_000, amplitude: 0.3)
        var b = [x]
        r.process(&b)
        XCTAssertEqual(b[0], x)
        // Flat program: 0 dB as well.
        XCTAssertEqual(EQRenderer().bypassLevelDB, [0])
        // Preamp only: the mean is exactly the preamp.
        XCTAssertEqual(EQRenderer.levelMatchDB(EQSettings(preampDB: -7, filters: []), sampleRate: fs), -7, accuracy: 1e-9)
        // Band above Nyquist → falls back to the preamp.
        XCTAssertEqual(EQRenderer.levelMatchDB(Self.minus7, sampleRate: 3_000), -7)
        // The full correction differs from the preamp alone (the filters count).
        let full = EQRenderer.levelMatchDB(Self.minus7, sampleRate: fs)
        XCTAssertNotEqual(full, -7, accuracy: 0.05)
        XCTAssertLessThan(full, 0)
    }

    func testPerChannelLevels() throws {
        let r = EQRenderer(sampleRate: fs)
        try r.setEQ(StereoEQ(left: EQSettings(preampDB: -7, filters: []), right: EQSettings(preampDB: -3, filters: [])), immediate: true)
        XCTAssertEqual(r.bypassLevelDB.count, 2)
        XCTAssertEqual(r.bypassGainDB(channel: 0), -7, accuracy: 1e-9)
        XCTAssertEqual(r.bypassGainDB(channel: 1), -3, accuracy: 1e-9)
        XCTAssertEqual(r.bypassGainDB(channel: 5), -3, accuracy: 1e-9)
    }

    // MARK: Click-free ramps

    private func tone(_ n: Int, offset: Int = 0) -> [Float] {
        (0..<n).map { i in
            let t = Double(i + offset) / 48_000
            return Float(0.2 * sin(2 * .pi * 1_000 * t) + 0.2 * sin(2 * .pi * 97 * t))
        }
    }

    /// Runs 0.5 s, applies `change`, runs 0.5 s in 512-frame callbacks; returns (steady, transition) 2nd-difference.
    private func secondDifference(transition: Double, setup: (EQRenderer) throws -> Void = { _ in },
                                  change: (EQRenderer) throws -> Void) throws -> (steady: Float, transition: Float) {
        let r = try renderer(transition: transition)
        try setup(r)
        var first = [tone(24_000)]
        r.process(&first)
        try change(r)
        let second = tone(24_000, offset: 24_000)
        var out: [Float] = []
        var i = 0
        while i < 24_000 {
            var chunk = [Array(second[i..<min(24_000, i + 512)])]
            r.process(&chunk)
            out += chunk[0]
            i += 512
        }
        let y = first[0] + out
        let steady = max(DSPCheck.maxSecondDifference(y, 9_600..<24_000), DSPCheck.maxSecondDifference(y, 33_600..<48_000))
        return (steady, DSPCheck.maxSecondDifference(y, 24_000..<33_600))
    }

    func testMatchedBypassToggleIsClickFree() throws {
        let on = try secondDifference(transition: 0.02) { $0.setBypass(true) }
        let hard = try secondDifference(transition: 0) { $0.setBypass(true) }
        print("[t31] bypass toggle 2nd-diff steady \(on.steady), ramp \(on.transition), hard \(hard.transition / hard.steady)×")
        XCTAssertLessThanOrEqual(on.transition, 1.1 * on.steady)
        XCTAssertGreaterThan(hard.transition, 1.1 * hard.steady, "metric must detect a hard switch")
    }

    func testGainChangesWhileBypassedAreClickFree() throws {
        // Mode switch while bypassed: −x dB → 0 dB ramps.
        let mode = try secondDifference(transition: 0.02, setup: { $0.setBypass(true) }) { $0.setBypassMode(.bitTransparent) }
        let modeHard = try secondDifference(transition: 0, setup: { $0.setBypass(true) }) { $0.setBypassMode(.bitTransparent) }
        // Program swap while bypassed: the bypass gain target changes (−x dB → −12 dB).
        let swap = try secondDifference(transition: 0.02, setup: { $0.setBypass(true) }) {
            try $0.setEQ(StereoEQ(linked: EQSettings(preampDB: -12, filters: [])))
        }
        print("[t31] mode switch 2nd-diff steady \(mode.steady) ramp \(mode.transition) (hard \(modeHard.transition / modeHard.steady)×); swap steady \(swap.steady) ramp \(swap.transition)")
        XCTAssertLessThanOrEqual(mode.transition, 1.1 * mode.steady)
        XCTAssertGreaterThan(modeHard.transition, 1.1 * modeHard.steady)
        XCTAssertLessThanOrEqual(swap.transition, 1.1 * swap.steady)
    }

    /// Sample-level check: the dry gain moves by at most one ramp step per frame (no jump), from 1 to the target.
    func testRampHasNoDiscontinuity() throws {
        let r = try renderer(mode: .bitTransparent)
        r.setBypass(true)
        var warm = [[Float](repeating: 0.5, count: 2_000)]
        r.process(&warm)
        r.setBypassMode(.levelMatched)
        var dc = [[Float](repeating: 0.5, count: 2_000)]
        r.process(&dc)
        let g = dc[0].map { $0 / 0.5 }
        let target = Float(pow(10, r.bypassGainDB() / 20))
        let step: Float = 1 / 960
        XCTAssertLessThanOrEqual(abs(g[0] - 1), step * 1.01)
        for i in 1..<g.count { XCTAssertLessThanOrEqual(abs(g[i] - g[i - 1]), step * 1.01, "frame \(i)") }
        XCTAssertEqual(g.last!, target, accuracy: 1e-6)
    }

    // MARK: Per-pair (T25)

    /// A bypassed pair lane is level-matched like the primary: on vs bypassed within 0.5 dB through the IO cycle.
    func testPairLaneBypassIsLevelMatched() throws {
        func lane(bypassed: Bool, mode: EQRenderer.BypassMode = .levelMatched) throws -> Double {
            let frames = 512, cycles = 280
            let main = EQRenderer()
            var cfg = EQRenderer.Configuration(maxChannels: 2)
            cfg.limiter.enabled = false
            cfg.bypassMode = mode
            let l = EQRenderer(configuration: cfg)
            try l.setEQ(StereoEQ(linked: Self.minus7), immediate: true)
            l.setBypass(bypassed)
            let b = T25PairRenderTests.Buffers(frames: frames, outChannels: 4)
            let (keep, body) = CorrectionEngine.makeIOCycleBody(renderer: main, outputChannels: [0, 1], sampleRate: 48_000,
                                                                tapFirstChannel: 2, tapChannelCount: 2,
                                                                additionalPairs: [(l, [2, 3])])
            let x = Self.pink(frames * cycles, seed: 21)
            var out: [Float] = []
            for k in 0..<cycles {
                for i in 0..<frames { b.tap[2 * i] = x[k * frames + i]; b.tap[2 * i + 1] = x[k * frames + i] }
                body(b.inABL.unsafePointer, b.outABL.unsafeMutablePointer, frames)
                out += b.channel(2)
            }
            withExtendedLifetime(keep) {}
            return Self.rmsDB(out[(out.count / 3)...])
        }
        let on = try lane(bypassed: false), off = try lane(bypassed: true)
        let raw = try lane(bypassed: true, mode: .bitTransparent)
        print("[t31] pair lane pink RMS on \(on), matched bypass \(off), transparent bypass \(raw)")
        XCTAssertLessThan(abs(on - off), 0.5)
        XCTAssertGreaterThan(raw - on, 5)
    }

    func testEngineModePropagatesToPairLanes() throws {
        let engine = CorrectionEngine(configuration: .init(output: .device(uid: "none"), source: .processes(pids: [], deviceUID: nil)))
        let p = Profile(name: "Speakers", filters: [], preampDB: -7)
        engine.setPairs([.init(channels: [2, 3], profile: p)])
        XCTAssertEqual(engine.pairRenderer(channels: [2, 3])?.bypassMode, .levelMatched)
        XCTAssertEqual(engine.pairRenderer(channels: [2, 3])?.bypassGainDB() ?? 0, -7, accuracy: 1e-9)
        engine.bypassMode = .bitTransparent
        XCTAssertEqual(engine.renderer.bypassMode, .bitTransparent)
        XCTAssertEqual(engine.pairRenderer(channels: [2, 3])?.bypassMode, .bitTransparent)
        XCTAssertEqual(engine.status.bypassMode, .bitTransparent)
        // Lanes created after the switch inherit it.
        engine.setPairs([.init(channels: [2, 3], profile: p), .init(channels: [4, 5], profile: p)])
        XCTAssertEqual(engine.pairRenderer(channels: [4, 5])?.bypassMode, .bitTransparent)
        engine.bypassMode = .levelMatched
        try engine.apply(profile: p)
        XCTAssertEqual(engine.status.bypassGainDB, -7, accuracy: 1e-9)
    }

    // MARK: Realtime safety

    /// Processing while another thread flips the bypass mode, toggles bypass and swaps programs allocates nothing.
    func testModeSwitchingIsRealtimeSafe() throws {
        let probe = RuntimeProbe.shared
        try XCTSkipUnless(probe.available, "Swift runtime instrumentation hooks not found")
        let r = try renderer()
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
                r.setBypassMode(k % 2 == 0 ? .levelMatched : .bitTransparent)
                r.setBypass(k % 3 != 0)
                try? r.setEQ(StereoEQ(linked: k % 5 == 0 ? TestProfiles.speakers : Self.minus7))
                usleep(300)
            }
        }
        controller.start()
        let counts = probe.measure {
            for _ in 0..<2_000 { r.process(inputs: ptrs, inputCount: 2, outputs: ptrs, outputCount: 2, frameCount: frames) }
        }
        stop.set()
        while controller.isExecuting { usleep(1_000) }
        print("[t31 rt-safety] allocs \(counts.allocs), retains \(counts.retains), releases \(counts.releases)")
        XCTAssertEqual(counts.allocs, 0)
        if EngineTestEnv.isOptimized {
            XCTAssertEqual(counts.retains, 0)
            XCTAssertEqual(counts.releases, 0)
        }
    }
}

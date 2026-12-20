import Foundation
import RTCore
@_spi(Testing) import RTEngine
import RTProfile
import XCTest

/// SB3: mains + subwoofers in one `EQRenderer` program: crossover, sub feed, trims, and bypass keeping the system.
final class SB3BassManagedRendererTests: XCTestCase {
    let fs = 48_000.0
    let length = 16_384
    let amp: Float = 0.25

    private func renderer(mode: EQRenderer.BypassMode = .levelMatched, limiter: Bool = true) -> EQRenderer {
        var cfg = EQRenderer.Configuration(maxChannels: 6, transitionSeconds: 0, bypassMode: mode)
        cfg.limiter.enabled = limiter
        return EQRenderer(configuration: cfg, sampleRate: fs)
    }

    private func impulse(_ left: Float, _ right: Float) -> [[Float]] {
        var l = [Float](repeating: 0, count: length), r = l
        l[0] = left * amp; r[0] = right * amp
        return [l, r]
    }

    /// |DTFT| in dB of `ir` / amp at `f`.
    private func magnitudeDB(_ ir: [Float], _ f: Double) -> Double {
        let w = 2 * Double.pi * f / fs
        var re = 0.0, im = 0.0
        for (n, v) in ir.enumerated() where v != 0 { re += Double(v) * cos(w * Double(n)); im -= Double(v) * sin(w * Double(n)) }
        return 20 * log10(max(1e-12, (re * re + im * im).squareRoot() / Double(amp)))
    }

    private let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 16_000, pointsPerOctave: 3)

    private func bass(_ subs: [Subwoofer] = [Subwoofer(outputChannel: 2)], slope: Crossover.Slope = .lr4,
                      highPass: Bool = true) -> BassManagement {
        BassManagement(crossover: Crossover(frequency: 80, slope: slope), highPassMains: highPass, subwoofers: subs)
    }

    func testMainPlusSubSumsFlatForLinkwitzRiley() throws {
        for slope in [Crossover.Slope.lr4, .lr8, .lr2] {
            let r = renderer()
            let sub = Subwoofer(outputChannel: 2, inverted: !slope.sumsInPhase)
            try r.setEQ(channels: [], bassManagement: bass([sub], slope: slope))
            let out = r.process(inputs: impulse(1, 1), outputCount: 3)
            let sum = zip(out[0], out[2]).map { $0 + $1 }
            for f in grid {
                XCTAssertEqual(magnitudeDB(sum, f), 0, accuracy: 0.05, "\(slope) at \(f) Hz")
            }
            XCTAssertEqual(out[0], out[1], "linked mains")
        }
    }

    func testSubFeedIsTheMeanOfLeftAndRight() throws {
        let r = renderer()
        try r.setEQ(channels: [], bassManagement: bass(highPass: false))
        let out = r.process(inputs: impulse(1, 0), outputCount: 3)
        XCTAssertEqual(magnitudeDB(out[2], 20), -6.02, accuracy: 0.05, "left only: half the bass")
        XCTAssertEqual(magnitudeDB(out[0], 30), 0, accuracy: 0.01, "full-range mains untouched")
        XCTAssertLessThan(magnitudeDB(out[1], 1_000), -200, "right stays silent")
    }

    func testSubMatchesExpectedResponseWithEQAndLevel() throws {
        let r = renderer()
        let sub = Subwoofer(outputChannel: 3, eq: EQSettings(preampDB: -2, filters: [PEQFilter(kind: .peaking, frequency: 45, gainDB: -6, q: 3)]),
                            levelDB: 3)
        let mainEQ = EQSettings(preampDB: -1, filters: [PEQFilter(kind: .peaking, frequency: 300, gainDB: -3, q: 2)])
        try r.setEQ(channels: [mainEQ], bassManagement: bass([sub]))
        let out = r.process(inputs: impulse(1, 1), outputCount: 3)
        let subExpected = r.expectedResponse(on: grid, channel: 2)
        let mainExpected = r.expectedResponse(on: grid, channel: 0)
        for (i, f) in grid.enumerated() where f <= 300 {
            XCTAssertEqual(magnitudeDB(out[2], f), subExpected.magnitudeDB[i], accuracy: 0.05, "sub at \(f) Hz")
        }
        for (i, f) in grid.enumerated() where f >= 40 {
            XCTAssertEqual(magnitudeDB(out[0], f), mainExpected.magnitudeDB[i], accuracy: 0.05, "main at \(f) Hz")
        }
    }

    func testSubDelayAndPolarity() throws {
        let r = renderer()
        try r.setEQ(channels: [], bassManagement: bass([Subwoofer(outputChannel: 2, delayMS: 2, inverted: true)], highPass: false))
        let out = r.process(inputs: impulse(1, 1), outputCount: 3)
        let plain = renderer()
        try plain.setEQ(channels: [], bassManagement: bass(highPass: false))
        let ref = plain.process(inputs: impulse(1, 1), outputCount: 3)
        let d = 96
        for i in 0..<(length - d) { XCTAssertEqual(out[2][i + d], -ref[2][i], accuracy: 1e-6) }
        for i in 0..<d { XCTAssertEqual(out[2][i], 0) }
    }

    func testTwoSubsGetTheirOwnTrims() throws {
        let r = renderer()
        try r.setEQ(channels: [], bassManagement: bass([Subwoofer(outputChannel: 2, levelDB: -6), Subwoofer(outputChannel: 3, levelDB: 2)]))
        let out = r.process(inputs: impulse(1, 1), outputCount: 4)
        XCTAssertEqual(magnitudeDB(out[2], 20) - magnitudeDB(out[3], 20), -8, accuracy: 0.01)
    }

    /// Bypass removes the EQs only: the crossover, sub level, delay and polarity stay, in both bypass modes.
    func testBypassKeepsTheSpeakerSystem() throws {
        for mode in EQRenderer.BypassMode.allCases {
            let r = renderer(mode: mode)
            let sub = Subwoofer(outputChannel: 2, eq: EQSettings(preampDB: -4, filters: [PEQFilter(kind: .peaking, frequency: 50, gainDB: -9, q: 4)]),
                                levelDB: 4, delayMS: 1, inverted: true)
            try r.setEQ(channels: [EQSettings(preampDB: -3, filters: [PEQFilter(kind: .peaking, frequency: 2_000, gainDB: -6, q: 1)])],
                        bassManagement: bass([sub]))
            r.setBypass(true)
            _ = r.process(inputs: impulse(0, 0), outputCount: 3)   // let the bypass ramp finish
            let out = r.process(inputs: impulse(1, 1), outputCount: 3)
            XCTAssertLessThan(magnitudeDB(out[2], 1_000), -40, "\(mode): the sub stays low-passed")
            XCTAssertLessThan(magnitudeDB(out[0], 20), -30, "\(mode): the mains stay high-passed")
            XCTAssertGreaterThan(magnitudeDB(out[0], 2_000), -6, "\(mode): main EQ dip (−9 dB here) bypassed")
            // Sub: level and polarity kept (+4 dB, inverted), delayed 48 samples, its EQ bypassed.
            XCTAssertEqual(out[2][0], 0)
            let peak = out[2].enumerated().max { abs($0.element) < abs($1.element) }!
            XCTAssertGreaterThan(peak.offset, 48)
            XCTAssertLessThan(peak.element, 0, "\(mode): polarity kept")
            let level = magnitudeDB(out[2], 20) - 0   // LR4 low-pass ≈ 0 dB at 20 Hz
            if mode == .bitTransparent {
                XCTAssertEqual(level, 4, accuracy: 0.1, "sub level kept, EQ removed")
            } else {
                XCTAssertLessThan(level, 4.01, "level-matched: never louder than its level")
            }
        }
    }

    func testNoSubwoofersMeansNoBassManagement() throws {
        let eq = [EQSettings(preampDB: -2, filters: [PEQFilter(kind: .peaking, frequency: 100, gainDB: -4, q: 2)])]
        let a = renderer(mode: .bitTransparent), b = renderer(mode: .bitTransparent)
        try a.setEQ(channels: eq)
        try b.setEQ(channels: eq, bassManagement: BassManagement(subwoofers: []))
        XCTAssertNil(b.bassManagement)
        let input = impulse(1, 0.5)
        XCTAssertEqual(a.process(inputs: input, outputCount: 2), b.process(inputs: input, outputCount: 2))
        a.setBypass(true); b.setBypass(true)
        let bypassed = a.process(inputs: input, outputCount: 2)
        XCTAssertEqual(bypassed, b.process(inputs: input, outputCount: 2))
        XCTAssertEqual(bypassed, input, "bit-transparent bypass without subs is still bit-transparent")
    }

    func testLimiterProtectsTheSubOutputEvenWhenBypassed() throws {
        let r = renderer(mode: .bitTransparent)
        try r.setEQ(channels: [], bassManagement: bass([Subwoofer(outputChannel: 2, levelDB: 10)]))
        r.setBypass(true)
        let n = 9_600
        let tone = (0..<n).map { Float(0.9 * sin(2 * Double.pi * 40 * Double($0) / fs)) }
        let out = r.process(inputs: [tone, tone], outputCount: 3)
        let ceiling = Float(pow(10, -0.3 / 20))
        XCTAssertLessThanOrEqual(out[2].map(abs).max()!, ceiling + 1e-6)
        XCTAssertGreaterThan(r.statistics().limitedFrames, 0)
    }

    func testMonoMainsAndTooManyChannels() throws {
        let r = renderer()
        try r.setEQ(channels: [], bassManagement: bass(highPass: false), mainChannels: 1)
        let out = r.process(inputs: impulse(1, 0), outputCount: 2)
        XCTAssertEqual(magnitudeDB(out[0], 1_000), -6.02, accuracy: 0.01, "a mono main gets the mean of L and R")
        XCTAssertEqual(magnitudeDB(out[1], 20), -6.02, accuracy: 0.05)

        let small = EQRenderer(configuration: EQRenderer.Configuration(maxChannels: 2), sampleRate: fs)
        XCTAssertThrowsError(try small.setEQ(channels: [], bassManagement: bass())) { e in
            XCTAssertEqual(e as? EQRenderer.ConfigurationError, .tooManyChannels(count: 3, max: 2))
        }
    }

    /// Turning bass management on and off mid-stream crossfades: no non-finite samples, no jump above the inputs.
    func testSwitchingCrossfadesCleanly() throws {
        var cfg = EQRenderer.Configuration(maxChannels: 4, transitionSeconds: 0.02)
        cfg.limiter.enabled = false
        let r = EQRenderer(configuration: cfg, sampleRate: fs)
        let n = 48_000
        let tone = (0..<n).map { Float(0.3 * sin(2 * Double.pi * 60 * Double($0) / fs)) }
        var outs: [[Float]] = []
        for k in 0..<10 {
            if k == 3 { try r.setEQ(channels: [], bassManagement: bass()) }
            if k == 6 { try r.setEQ(channels: [], bassManagement: bass([Subwoofer(outputChannel: 2)], slope: .lr8)) }
            if k == 8 { try r.setEQ(channels: []) }
            let slice = [Array(tone[(k * 4_800)..<((k + 1) * 4_800)]), Array(tone[(k * 4_800)..<((k + 1) * 4_800)])]
            outs.append(contentsOf: [r.process(inputs: slice, outputCount: 3)[0]])
        }
        let all = outs.flatMap { $0 }
        XCTAssertTrue(all.allSatisfy(\.isFinite))
        XCTAssertLessThan(all.map(abs).max()!, 0.6)
        XCTAssertEqual(r.statistics().nonFiniteResets, 0)
    }

    /// No Swift allocation and no ARC on the audio thread with bass-managed programs swapping (crossover changes,
    /// bypass toggles, on/off), 2 inputs into 4 interleaved outputs.
    func testBassManagedProcessDoesNotAllocateOrTouchARC() throws {
        let probe = RuntimeProbe.shared
        try XCTSkipUnless(probe.available, "Swift runtime instrumentation hooks not found")
        let r = EQRenderer()
        let a = bass([Subwoofer(outputChannel: 2, eq: EQSettings(filters: [PEQFilter(kind: .peaking, frequency: 40, gainDB: -5, q: 3)]),
                                delayMS: 3)])
        let b = bass([Subwoofer(outputChannel: 2), Subwoofer(outputChannel: 3, inverted: true)], slope: .lr8)
        try r.setEQ(channels: [TestProfiles.tenBand], bassManagement: a, immediate: true)
        let frames = 512
        let input = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames)
        let output = UnsafeMutablePointer<Float>.allocate(capacity: 4 * frames)
        let ip = UnsafeMutablePointer<EQChannelPointer>.allocate(capacity: 2)
        let op = UnsafeMutablePointer<EQChannelPointer>.allocate(capacity: 4)
        defer { input.deallocate(); output.deallocate(); ip.deallocate(); op.deallocate() }
        var rng = Noise(seed: 5)
        for i in 0..<(2 * frames) { input[i] = rng.next() * 0.1 }
        for c in 0..<2 { (ip + c).initialize(to: EQChannelPointer(base: input + c, stride: 2)) }
        for c in 0..<4 { (op + c).initialize(to: EQChannelPointer(base: output + c, stride: 4)) }
        r.process(inputs: ip, inputCount: 2, outputs: op, outputCount: 4, frameCount: frames)   // warm-up
        let stop = UnsafeMutablePointer<Int>.allocate(capacity: 1); stop.initialize(to: 0)
        defer { stop.deallocate() }
        let control = Thread {
            var k = 0
            while stop.pointee == 0 {
                try? r.setEQ(channels: [k % 2 == 0 ? TestProfiles.speakers : TestProfiles.tenBand],
                             bassManagement: k % 3 == 0 ? nil : (k % 2 == 0 ? a : b))
                r.setBypass(k % 7 == 3)
                if k % 11 == 5 { r.setBypassMode(k % 2 == 0 ? .bitTransparent : .levelMatched) }
                k += 1
                usleep(300)
            }
        }
        control.start()
        let counts = probe.measure {
            for _ in 0..<4_000 { r.process(inputs: ip, inputCount: 2, outputs: op, outputCount: 4, frameCount: frames) }
        }
        stop.pointee = 1
        while !control.isFinished { usleep(1_000) }
        XCTAssertGreaterThan(r.statistics().programSwaps, 20)
        XCTAssertEqual(counts.allocs, 0)
        XCTAssertEqual(counts.retains, 0)
        XCTAssertEqual(counts.releases, 0)
        XCTAssertEqual(r.statistics().nonFiniteResets, 0)
    }
}

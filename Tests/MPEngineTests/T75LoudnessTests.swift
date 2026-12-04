import CoreAudio
@_spi(Testing) import MPEngine
import MPCore
import MPProfile
import XCTest

/// T75: BS.1770-4 / EBU R 128 loudness of the corrected output — K-weighting, gating (EBU Tech 3341-style synthesized
/// signals), the integration window's resets, the gating histogram, and the realtime-safe IO-side path.
final class T75LoudnessTests: XCTestCase {
    /// Stereo 1 kHz sine segments (peak level in dBFS, seconds), phase-continuous, identical on both channels.
    private func sine(_ segments: [(dbfs: Double, seconds: Double)], rate: Double, f: Double = 1000) -> [[Float]] {
        var x: [Float] = []
        var i = 0
        for seg in segments {
            let a = pow(10, seg.dbfs / 20), n = Int((seg.seconds * rate).rounded())
            x.reserveCapacity(x.count + n)
            for k in 0..<n { x.append(Float(a * sin(2 * .pi * f * Double(i + k) / rate))) }
            i += n
        }
        return [x, x]
    }

    // MARK: K-weighting

    func testKWeightingMatchesTheBS1770TableAt48kHz() {
        let s = KWeighting.shelf(sampleRate: 48_000), h = KWeighting.highPass(sampleRate: 48_000)
        XCTAssertEqual(s.b0, 1.53512485958697, accuracy: 1e-7)
        XCTAssertEqual(s.b1, -2.69169618940638, accuracy: 1e-7)
        XCTAssertEqual(s.b2, 1.19839281085285, accuracy: 1e-7)
        XCTAssertEqual(s.a1, -1.69065929318241, accuracy: 1e-7)
        XCTAssertEqual(s.a2, 0.73248077421585, accuracy: 1e-7)
        XCTAssertEqual(h.a1, -1.99004745483398, accuracy: 1e-7)
        XCTAssertEqual(h.a2, 0.99007225036621, accuracy: 1e-7)
        XCTAssertEqual([h.b0, h.b1, h.b2], [1, -2, 1])
    }

    func testKWeightingResponseIsTheSameAtEveryRate() {
        // +0.691 dB at 1 kHz (what the −0.691 constant cancels), ≈ +4 dB shelf above 2 kHz, high-pass in the bass.
        for rate in [44_100.0, 48_000, 88_200, 96_000, 192_000] {
            // Bilinear transform: the curve is exact at the prototype's corner frequencies and drifts by a few
            // hundredths of a dB elsewhere between rates (as in libebur128).
            XCTAssertEqual(KWeighting.gainDB(at: 997, sampleRate: rate), 0.691, accuracy: 0.05, "\(rate)")
            for f in [20.0, 100, 500, 2000, 8000, 16_000] {
                XCTAssertEqual(KWeighting.gainDB(at: f, sampleRate: rate), KWeighting.gainDB(at: f, sampleRate: 48_000),
                               accuracy: f > 10_000 ? 0.25 : 0.05, "\(f) Hz at \(rate)")
            }
        }
        XCTAssertLessThan(KWeighting.gainDB(at: 20, sampleRate: 48_000), -10)
        XCTAssertEqual(KWeighting.gainDB(at: 8000, sampleRate: 48_000), 4.0, accuracy: 0.3)
    }

    // MARK: Tech 3341-style reference signals

    /// Case 1: stereo 1 kHz at −23 dBFS, 20 s → −23.0 LUFS (M, S and I), at 44.1, 48 and 96 kHz.
    func testMinus23dBFSSineReadsMinus23LUFSAtEveryRate() {
        for rate in [44_100.0, 48_000, 96_000] {
            let l = LoudnessMeter.measure(sine([(-23, 20)], rate: rate), sampleRate: rate)
            print(String(format: "[T75] 1 kHz −23 dBFS stereo @ %.0f Hz: M %.3f S %.3f I %.3f LUFS", rate,
                         l.momentaryLUFS ?? .nan, l.shortTermLUFS ?? .nan, l.integratedLUFS ?? .nan))
            XCTAssertEqual(l.integratedLUFS ?? 0, -23, accuracy: 0.1, "\(rate)")
            XCTAssertEqual(l.momentaryLUFS ?? 0, -23, accuracy: 0.1, "\(rate)")
            XCTAssertEqual(l.shortTermLUFS ?? 0, -23, accuracy: 0.1, "\(rate)")
        }
    }

    /// Case 2: −33 dBFS → −33.0 LUFS.
    func testMinus33dBFSSineReadsMinus33LUFS() {
        let l = LoudnessMeter.measure(sine([(-33, 20)], rate: 48_000), sampleRate: 48_000)
        print(String(format: "[T75] case 2 (−33 dBFS): I %.3f LUFS", l.integratedLUFS ?? .nan))
        XCTAssertEqual(l.integratedLUFS ?? 0, -33, accuracy: 0.1)
    }

    /// Case 3: −36 / −23 / −36 dBFS (10, 60, 10 s) → −23.0: the relative gate drops the −36 parts.
    func testRelativeGateDropsTheQuietParts() {
        let l = LoudnessMeter.measure(sine([(-36, 10), (-23, 60), (-36, 10)], rate: 48_000), sampleRate: 48_000)
        print(String(format: "[T75] case 3: I %.3f LUFS", l.integratedLUFS ?? .nan))
        XCTAssertEqual(l.integratedLUFS ?? 0, -23, accuracy: 0.1)
    }

    /// Case 4: −72 / −36 / −23 / −36 / −72 dBFS (10, 10, 60, 10, 10 s) → −23.0: absolute and relative gates.
    func testAbsoluteAndRelativeGates() {
        let l = LoudnessMeter.measure(sine([(-72, 10), (-36, 10), (-23, 60), (-36, 10), (-72, 10)], rate: 48_000),
                                      sampleRate: 48_000)
        print(String(format: "[T75] case 4: I %.3f LUFS", l.integratedLUFS ?? .nan))
        XCTAssertEqual(l.integratedLUFS ?? 0, -23, accuracy: 0.1)
    }

    /// Case 5: −26 / −20 / −26 dBFS (20, 20.1, 20 s) → −23.0.
    func testLevelStepsIntegrateToMinus23() {
        let l = LoudnessMeter.measure(sine([(-26, 20), (-20, 20.1), (-26, 20)], rate: 48_000), sampleRate: 48_000)
        print(String(format: "[T75] case 5: I %.3f LUFS", l.integratedLUFS ?? .nan))
        XCTAssertEqual(l.integratedLUFS ?? 0, -23, accuracy: 0.1)
    }

    func testOneChannelReadsThreeDBBelowBoth() {
        let st = sine([(-20, 5)], rate: 48_000)
        let mono = LoudnessMeter.measure([st[0], [Float](repeating: 0, count: st[0].count)], sampleRate: 48_000)
        XCTAssertEqual(mono.integratedLUFS ?? 0, -23.01, accuracy: 0.1)
    }

    func testSilenceGivesNoIntegratedValue() {
        let z = [Float](repeating: 0, count: 48_000 * 3)
        let l = LoudnessMeter.measure([z, z], sampleRate: 48_000)
        XCTAssertNil(l.integratedLUFS)
        XCTAssertEqual(l.momentaryLUFS, OutputLoudness.floorLUFS)
        XCTAssertEqual(l.shortTermLUFS, OutputLoudness.floorLUFS)
        // Below the absolute gate is silence too.
        let q = LoudnessMeter.measure(sine([(-75, 3)], rate: 48_000), sampleRate: 48_000)
        XCTAssertNil(q.integratedLUFS)
        XCTAssertEqual(q.momentaryLUFS ?? 0, -75, accuracy: 0.2)
    }

    func testMomentaryAndShortTermNeedTheirWindowFirst() {
        let m = LoudnessMeter()
        let z = pow(10, (-20 + 0.691) / 10)   // a −20 LUFS sub-block
        for _ in 0..<3 { m.push(subBlockMeanSquare: z) }
        XCTAssertNil(m.reading.momentaryLUFS)
        m.push(subBlockMeanSquare: z)
        XCTAssertEqual(m.reading.momentaryLUFS ?? 0, -20, accuracy: 1e-9)
        XCTAssertNil(m.reading.shortTermLUFS)
        for _ in 0..<26 { m.push(subBlockMeanSquare: z) }
        XCTAssertEqual(m.reading.shortTermLUFS ?? 0, -20, accuracy: 1e-9)
        XCTAssertEqual(m.reading.integratedLUFS ?? 0, -20, accuracy: 0.01)
    }

    // MARK: Integration window (resets)

    private func z(_ lufs: Double) -> Double { pow(10, (lufs + 0.691) / 10) }

    func testManualResetRestartsIntegrationOnly() {
        let m = LoudnessMeter()
        for _ in 0..<50 { m.push(subBlockMeanSquare: z(-30)) }
        XCTAssertEqual(m.reading.integratedLUFS ?? 0, -30, accuracy: 0.01)
        m.reset()
        XCTAssertNil(m.reading.integratedLUFS, "shows — until a block of the new programme was measured")
        XCTAssertEqual(m.reading.momentaryLUFS ?? 0, -30, accuracy: 1e-9, "momentary keeps running")
        XCTAssertEqual(m.reading.integrationSeconds, 0)
        for _ in 0..<3 { m.push(subBlockMeanSquare: z(-15)) }
        XCTAssertNil(m.reading.integratedLUFS, "the first block lies wholly inside the new programme")
        for _ in 0..<20 { m.push(subBlockMeanSquare: z(-15)) }
        XCTAssertEqual(m.reading.integratedLUFS ?? 0, -15, accuracy: 0.01, "nothing of the old programme left")
        XCTAssertEqual(m.reading.integrationSeconds, 2.3, accuracy: 1e-9)
    }

    func testSilenceOfThreeSecondsThenAudioStartsANewProgramme() {
        let m = LoudnessMeter()
        for _ in 0..<50 { m.push(subBlockMeanSquare: z(-30)) }
        // 2 s of silence: same programme.
        for _ in 0..<20 { m.push(subBlockMeanSquare: 0) }
        for _ in 0..<50 { m.push(subBlockMeanSquare: z(-18)) }
        let both = try? XCTUnwrap(m.reading.integratedLUFS)
        XCTAssertNotNil(both)
        XCTAssertLessThan(both ?? 0, -18.5, "the −30 part still counts")
        let resetsBefore = m.resets
        // ≥ 3 s of silence (every block below the absolute gate), then audio: new programme.
        for _ in 0..<4 { m.push(subBlockMeanSquare: z(-80)) }   // the blocks straddling the end of the music
        let withTail = m.reading.integratedLUFS
        for _ in 0..<31 { m.push(subBlockMeanSquare: z(-80)) }
        XCTAssertEqual(m.reading.integratedLUFS ?? 0, withTail ?? 1, accuracy: 1e-9, "silence alone does not reset")
        XCTAssertEqual(m.resets, resetsBefore)
        for _ in 0..<30 { m.push(subBlockMeanSquare: z(-25)) }
        XCTAssertEqual(m.resets, resetsBefore + 1)
        // The new programme starts with the first block above the gate, lead-in included (as a meter reset during the
        // silence would): blocks holding ¼, ½, ¾ and then all of the −25 LUFS signal.
        let lead = (1...30).map { k in z(-25) * Double(min(k, 4)) / 4 + z(-80) * Double(max(0, 4 - k)) / 4 }
        let expected = LoudnessHistogram.exactIntegratedLUFS(blockMeanSquares: lead)
        XCTAssertEqual(m.reading.integratedLUFS ?? 0, expected ?? 1, accuracy: 0.01)
        XCTAssertEqual(m.reading.integratedLUFS ?? 0, -25, accuracy: 0.3)
    }

    func testProgrammeKeyChangeResetsAndARestartOnTheSameOutputDoesNot() {
        let m = LoudnessMeter()
        let a = LoudnessMeter.ProgrammeKey(outputUID: "dev", profileID: nil, bypassed: false)
        let r1 = LoudnessRing(channels: 2, sampleRate: 48_000)
        r1.process(sine([(-23, 5)], rate: 48_000))
        var l = m.update(from: r1, key: a)
        XCTAssertEqual(l.integratedLUFS ?? 0, -23, accuracy: 0.1)
        // Engine restart on the same output (new ring): integration kept, windows restart.
        let r2 = LoudnessRing(channels: 2, sampleRate: 48_000)
        l = m.update(from: r2, key: a)
        XCTAssertNil(l.momentaryLUFS)
        XCTAssertEqual(l.integratedLUFS ?? 0, -23, accuracy: 0.1)
        r2.process(sine([(-13, 1)], rate: 48_000))
        l = m.update(from: r2, key: a)
        XCTAssertGreaterThan(l.integratedLUFS ?? -100, -22.5, "same programme: the louder second counts in")
        // Bypass toggled, profile changed, output changed: each starts a new programme.
        for (i, k) in [LoudnessMeter.ProgrammeKey(outputUID: "dev", profileID: nil, bypassed: true),
                       LoudnessMeter.ProgrammeKey(outputUID: "dev", profileID: UUID(), bypassed: true),
                       LoudnessMeter.ProgrammeKey(outputUID: "other", profileID: nil, bypassed: true)].enumerated() {
            let before = m.resets
            l = m.update(from: r2, key: k)
            XCTAssertEqual(m.resets, before + 1, "change \(i)")
            XCTAssertNil(l.integratedLUFS, "change \(i)")
            r2.process(sine([(-30, 1)], rate: 48_000))
            l = m.update(from: r2, key: k)
            XCTAssertEqual(l.integratedLUFS ?? 0, -30, accuracy: 0.1, "change \(i)")
        }
        // Same key again: no reset.
        let before = m.resets
        _ = m.update(from: r2, key: LoudnessMeter.ProgrammeKey(outputUID: "other", profileID: nil, bypassed: true))
        XCTAssertEqual(m.resets, before)
    }

    // MARK: Histogram

    func testHistogramIntegrationMatchesTheExactBlockList() {
        var rng = Noise(seed: 11)
        for trial in 0..<6 {
            var h = LoudnessHistogram()
            var zs: [Double] = []
            let centre = -40.0 + Double(trial) * 6
            for i in 0..<20_000 {
                // Music-like spread plus quiet passages and silence around the gates.
                let r = Double(rng.next())
                let l = i % 7 == 0 ? centre - 15 + 10 * r : i % 13 == 0 ? -75 + 6 * r : centre + 8 * r
                let zz = pow(10, (l + 0.691) / 10)
                zs.append(zz); h.add(meanSquare: zz)
            }
            let exact = LoudnessHistogram.exactIntegratedLUFS(blockMeanSquares: zs)
            XCTAssertNotNil(exact)
            XCTAssertEqual(h.integratedLUFS ?? 0, exact ?? 1, accuracy: 0.005, "trial \(trial)")
        }
        // Blocks louder than the top bin still count with their exact energy.
        var h = LoudnessHistogram()
        h.add(meanSquare: pow(10, (25 + 0.691) / 10))
        XCTAssertEqual(h.integratedLUFS ?? 0, 25, accuracy: 1e-9)
    }

    // MARK: Engine IO path

    private func ioBody(rate: Double, frames: Int) throws -> (AnyObject, (Double, Int) -> Void, () -> Void) {
        let r = EQRenderer()
        try r.setEQ(StereoEQ(linked: EQSettings(preampDB: 0, filters: [])), immediate: true)
        try r.setSampleRate(rate)
        let inABL = AudioBufferList.allocate(maximumBuffers: 1)
        let outABL = AudioBufferList.allocate(maximumBuffers: 1)
        let tap = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames)
        let out = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames); out.initialize(repeating: 0, count: 2 * frames)
        inABL[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * frames), mData: tap)
        outABL[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * frames), mData: out)
        let (keep, body) = CorrectionEngine.makeIOCycleBody(renderer: r, outputChannels: [0, 1], sampleRate: rate,
                                                            tapFirstChannel: 0, tapChannelCount: 2)
        var phase = 0
        let cycle: (Double, Int) -> Void = { dbfs, count in
            let a = pow(10, dbfs / 20)
            for _ in 0..<count {
                for i in 0..<frames {
                    let v = Float(a * sin(2 * .pi * 1000 * Double(phase + i) / rate))
                    tap[2 * i] = v; tap[2 * i + 1] = v
                }
                phase += frames
                body(inABL.unsafePointer, outABL.unsafeMutablePointer, frames)
            }
        }
        let cleanup = { free(inABL.unsafeMutablePointer); free(outABL.unsafeMutablePointer); tap.deallocate(); out.deallocate() }
        return (keep, cycle, cleanup)
    }

    /// The engine measures what it writes: a −23 dBFS stereo sine through a flat correction reads −23 LUFS, and the
    /// engine status carries it.
    func testIOCycleMeasuresTheCorrectedOutput() throws {
        for rate in [44_100.0, 48_000, 96_000] {
            let (keep, cycle, cleanup) = try ioBody(rate: rate, frames: 512)
            defer { cleanup() }
            let meter = LoudnessMeter()
            XCTAssertNil(CorrectionEngine.ioCycleLoudness(keep, meter: meter)?.integratedLUFS)
            cycle(-23, Int(rate * 5 / 512))
            let l = try XCTUnwrap(CorrectionEngine.ioCycleLoudness(keep, meter: meter))
            print(String(format: "[T75] IO path −23 dBFS @ %.0f Hz: M %.3f I %.3f LUFS", rate, l.momentaryLUFS ?? .nan, l.integratedLUFS ?? .nan))
            XCTAssertEqual(l.integratedLUFS ?? 0, -23, accuracy: 0.1)
            XCTAssertEqual(l.momentaryLUFS ?? 0, -23, accuracy: 0.1)
        }
    }

    /// The IOProc body with the loudness path makes no Swift runtime allocation / ARC calls while another thread keeps
    /// draining and integrating, as `CorrectionEngine.status` does.
    func testIOCycleWithLoudnessIsRealtimeSafe() throws {
        let probe = RuntimeProbe.shared
        try XCTSkipUnless(probe.available, "Swift runtime instrumentation hooks not found")
        let frames = 512
        let r = EQRenderer()
        try r.setEQ(StereoEQ(linked: TestProfiles.tenBand), immediate: true)
        let inABL = AudioBufferList.allocate(maximumBuffers: 1)
        let outABL = AudioBufferList.allocate(maximumBuffers: 1)
        let tap = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames)
        var rng = Noise(seed: 5)
        for i in 0..<(2 * frames) { tap[i] = rng.next() * 0.1 }
        let out = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames); out.initialize(repeating: 0, count: 2 * frames)
        defer { free(inABL.unsafeMutablePointer); free(outABL.unsafeMutablePointer); tap.deallocate(); out.deallocate() }
        inABL[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * frames), mData: tap)
        outABL[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * frames), mData: out)
        let (keep, body) = CorrectionEngine.makeIOCycleBody(renderer: r, outputChannels: [0, 1], sampleRate: 48_000,
                                                            tapFirstChannel: 0, tapChannelCount: 2)
        let input = inABL.unsafePointer, output = outABL.unsafeMutablePointer
        let meter = LoudnessMeter()
        body(input, output, frames)
        let stop = UnsafeMutablePointer<Int>.allocate(capacity: 1); stop.initialize(to: 0)
        defer { stop.deallocate() }
        let polls = UnsafeMutablePointer<Int>.allocate(capacity: 1); polls.initialize(to: 0)
        defer { polls.deallocate() }
        let reader = Thread {
            while stop.pointee == 0 {
                _ = CorrectionEngine.ioCycleLoudness(keep, meter: meter)
                if polls.pointee % 50 == 49 { meter.reset() }
                polls.pointee += 1
                usleep(200)
            }
        }
        reader.start()
        let counts = probe.measure { for _ in 0..<3_000 { body(input, output, frames) } }
        stop.pointee = 1
        while !reader.isFinished { usleep(1000) }
        let l = CorrectionEngine.ioCycleLoudness(keep, meter: meter)
        withExtendedLifetime(keep) {}
        print("[rt-safety] IOProc body + loudness ×3000, \(polls.pointee) concurrent drains (\(EngineTestEnv.isOptimized ? "release" : "debug")): allocs \(counts.allocs), retains \(counts.retains), releases \(counts.releases)")
        XCTAssertGreaterThan(polls.pointee, 0)
        XCTAssertGreaterThan(l?.momentaryLUFS ?? -200, -40, "measured")
        XCTAssertEqual(counts.allocs, 0)
        if EngineTestEnv.isOptimized {
            XCTAssertEqual(counts.retains, 0)
            XCTAssertEqual(counts.releases, 0)
        } else {
            XCTAssertLessThanOrEqual(counts.retains, 2 * 3_000)
        }
    }

    /// Cost of the IO-side loudness path (K-filter + sub-block accumulation), stereo, 512 frames.
    func testLoudnessPathCost() {
        let rate = 48_000.0, frames = 512
        let ring = LoudnessRing(channels: 2, sampleRate: rate)
        let data = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames)
        var rng = Noise(seed: 9)
        for i in 0..<(2 * frames) { data[i] = rng.next() * 0.1 }
        let ptrs = UnsafeMutablePointer<EQChannelPointer>.allocate(capacity: 2)
        ptrs[0] = EQChannelPointer(base: data, stride: 2); ptrs[1] = EQChannelPointer(base: data + 1, stride: 2)
        defer { data.deallocate(); ptrs.deallocate() }
        let n = 5_000
        let t0 = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<n { ring.processForTesting(ptrs, count: 2, frames: frames) }
        let per = Double(DispatchTime.now().uptimeNanoseconds - t0) / Double(n)
        let period = Double(frames) / rate * 1e9
        print(String(format: "[perf] %@: loudness K-filter 2 ch × 512 frames = %.2f µs/call = %.3f%% of 10.67 ms",
                     EngineTestEnv.isOptimized ? "release" : "debug", per / 1000, 100 * per / period))
        XCTAssertLessThan(per / period, EngineTestEnv.isOptimized ? 0.01 : 0.5)
    }
}

import CoreAudio
import MPAudio
@_spi(Testing) import MPEngine
import MPCore
import MPProfile
import XCTest

/// SB4: subwoofer channels in the IO cycle (mixdown and device-stream taps) and the engine's sub plan.
final class SB4SubwooferEngineTests: XCTestCase {
    typealias Buffers = T49StreamTapTests.Buffers
    let rate = 48_000.0

    private func bass(_ channels: [Int] = [2], highPass: Bool = true) -> BassManagement {
        BassManagement(crossover: Crossover(frequency: 80), highPassMains: highPass,
                       subwoofers: channels.map { Subwoofer(outputChannel: $0) })
    }

    private func bassRenderer(_ bm: BassManagement, mains: EQSettings? = nil) throws -> EQRenderer {
        let r = EQRenderer()
        try r.setEQ(channels: mains.map { [$0] } ?? [], bassManagement: bm, immediate: true)
        return r
    }

    /// Mixdown tap (stereo): outs 1–2 = high-passed mains, out 3 = the low-passed mean of L and R; out 4 untouched.
    func testMixdownTapRendersTheSubChannelFromTheMainInput() throws {
        let frames = 16_384, amp: Float = 0.05
        let r = try bassRenderer(bass())
        let b = Buffers(frames: frames, tapChannels: 2, outChannels: 4)
        for i in 0..<frames { b.out[i * 4 + 3] = 0.123 }
        b.tap[0] = amp; b.tap[1] = amp
        let status = CorrectionEngine.simulateIOCycle(renderer: r, outputChannels: [0, 1], sampleRate: rate,
                                                      input: b.input, output: b.output, frameCount: frames,
                                                      tapFirstChannel: 2, tapChannelCount: 2, subwooferChannels: [2])
        let main = b.channel(0).map { Double($0) / Double(amp) }
        let sub = b.channel(2).map { Double($0) / Double(amp) }
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 10_000, pointsPerOctave: 3)
        let em = r.expectedResponse(on: grid, channel: 0), es = r.expectedResponse(on: grid, channel: 2)
        for (k, f) in grid.enumerated() {
            if f >= 40 { XCTAssertEqual(DSPCheck.magnitudeDB(main, at: f, sampleRate: rate), em.magnitudeDB[k], accuracy: 0.02, "main \(f)") }
            if f <= 320 { XCTAssertEqual(DSPCheck.magnitudeDB(sub, at: f, sampleRate: rate), es.magnitudeDB[k], accuracy: 0.02, "sub \(f)") }
        }
        let sum = zip(main, sub).map { $0 + $1 }
        for f in grid { XCTAssertEqual(DSPCheck.magnitudeDB(sum, at: f, sampleRate: rate), 0, accuracy: 0.05, "sum \(f)") }
        XCTAssertTrue(b.channel(3).allSatisfy { $0 == 0.123 }, "channel 4 is not written")
        XCTAssertEqual(status.outputLevel?.peakDBFS.count, 3, "the meter shows mains and the sub")
    }

    /// Device-stream tap (4 channels): what an app sent to the sub's channel is replaced by the sub feed; the
    /// remaining channel passes through bit-exact.
    func testStreamTapReplacesTheSubChannelAndPassesTheRest() throws {
        let frames = 2_048
        let r = try bassRenderer(bass(highPass: false))
        let b = Buffers(frames: frames, tapChannels: 4, outChannels: 4)
        b.fillNoise(seed: 3)
        _ = CorrectionEngine.simulateIOCycle(renderer: r, outputChannels: [0, 1], sampleRate: rate,
                                             input: b.input, output: b.output, frameCount: frames,
                                             tapFirstChannel: 2, tapChannelCount: 4, tapStreamFirstChannel: 0,
                                             subwooferChannels: [2])
        XCTAssertEqual(b.channel(3), b.tapChannel(3), "out 4 passed through")
        XCTAssertEqual(b.channel(0), b.tapChannel(0), "flat full-range mains are unity")
        // The sub is the low-passed mean of taps 0/1, not tap 2.
        let ref = EQRenderer()
        try ref.setEQ(channels: [], bassManagement: bass(highPass: false), immediate: true)
        let expect = ref.process(inputs: [b.tapChannel(0), b.tapChannel(1)], outputCount: 3)[2]
        for i in 0..<frames { XCTAssertEqual(b.channel(2)[i], expect[i], accuracy: 1e-6) }
    }

    /// The post insert and the loudness meter see the main channels only.
    func testPostInsertSeesTheMainsOnly() throws {
        let r = try bassRenderer(bass())
        let buf = CycleBuffers(frames: 512) { c, i in Float(sin(Double(i) * 0.05 + Double(c))) * 0.2 }
        let post = TestInsert(gain: 1)
        _ = CorrectionEngine.simulateIOCycle(renderer: r, outputChannels: [0, 1], sampleRate: rate,
                                             input: buf.inABL.unsafePointer, output: buf.outABL.unsafeMutablePointer,
                                             frameCount: 512, tapFirstChannel: 2, tapChannelCount: 2,
                                             post: post.insert(), subwooferChannels: [3])
        XCTAssertEqual(post.state.pointee.channels, 2)
        XCTAssertTrue((0..<512).contains { buf.output(3, $0) != 0 }, "sub on out 4 written")
        XCTAssertTrue((0..<512).allSatisfy { buf.output(2, $0) == 0 }, "out 3 untouched")
    }

    // MARK: Plan

    private func output(_ channels: Int, main: [Int] = [0, 1]) -> CorrectionEngine.OutputInfo {
        CorrectionEngine.OutputInfo(uid: "dev", name: "Scarlett", channels: main, deviceOutputChannels: channels)
    }

    private func profile(_ bm: BassManagement?) -> Profile {
        var p = Profile(name: "Desk"); p.bassManagement = bm; return p
    }

    func testPlanKeepsUsableSubsAndExplainsTheRest() {
        let plan = CorrectionEngine.subwooferPlan(for: profile(bass([2, 7, 1])), output: output(4), pairs: [])
        XCTAssertEqual(plan.bass?.outputChannels, [2])
        XCTAssertEqual(plan.problems.count, 2)
        XCTAssertNil(CorrectionEngine.subwooferPlan(for: profile(nil), output: output(4), pairs: []).bass)
        XCTAssertTrue(CorrectionEngine.subwooferPlan(for: profile(nil), output: output(4), pairs: []).problems.isEmpty)
    }

    func testEnabledPairsWinOverSubsAndNoUsableSubMeansNoBassManagement() {
        let on = CorrectionEngine.PairSetting(channels: [2, 3], enabled: true)
        let plan = CorrectionEngine.subwooferPlan(for: profile(bass([2])), output: output(4), pairs: [on])
        XCTAssertNil(plan.bass, "no high-passed mains without a sub")
        XCTAssertTrue(plan.problems.contains { $0.contains("overlaps") })
        XCTAssertTrue(plan.problems.contains { $0.contains("bass management is off") })
        let off = CorrectionEngine.PairSetting(channels: [2, 3], enabled: false)
        XCTAssertEqual(CorrectionEngine.subwooferPlan(for: profile(bass([2])), output: output(4), pairs: [off]).bass?.outputChannels, [2])
        // A two-output device has nowhere to put a sub.
        XCTAssertNil(CorrectionEngine.subwooferPlan(for: profile(bass([2])), output: output(2), pairs: []).bass)
    }
}

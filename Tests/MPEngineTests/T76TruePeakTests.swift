import CoreAudio
@_spi(Testing) import MPEngine
import MPCore
import MPProfile
import XCTest

/// T76: true peak (ITU-R BS.1770-4 Annex 2) of the corrected output, for the menu-bar needle.
final class T76TruePeakTests: XCTestCase {
    private func sine(_ f: Double, amplitude: Double, phase: Double, rate: Double, seconds: Double = 0.5) -> [Float] {
        (0..<Int(rate * seconds)).map { Float(amplitude * sin(2 * .pi * f * Double($0) / rate + phase)) }
    }
    private func db(_ x: Float) -> Double { 20 * log10(Double(x)) }

    func testFilterIsTheAnnex2Table() {
        XCTAssertEqual(TruePeak.coefficients.count, 4)
        XCTAssertTrue(TruePeak.coefficients.allSatisfy { $0.count == 12 })
        // Phases 0/3 and 1/2 are time-reversed copies.
        XCTAssertEqual(TruePeak.coefficients[0], TruePeak.coefficients[3].reversed())
        XCTAssertEqual(TruePeak.coefficients[1], TruePeak.coefficients[2].reversed())
        XCTAssertEqual(TruePeak.phases(sampleRate: 44_100), 4)
        XCTAssertEqual(TruePeak.phases(sampleRate: 48_000), 4)
        XCTAssertEqual(TruePeak.phases(sampleRate: 96_000), 1)
        XCTAssertEqual(TruePeak.phases(sampleRate: 192_000), 0)
    }

    /// A sine at fs/4 sampled 45° off its crests: every sample is at −3 dB of the waveform's peak; the true peak
    /// reads the peak (Annex 2 tolerance 0.5 dB).
    func testInterSamplePeakAtQuarterRate() {
        for rate in [44_100.0, 48_000] {
            let x = sine(rate / 4, amplitude: 0.5, phase: .pi / 4, rate: rate)
            let sp = x.map(abs).max()!
            let tp = TruePeak.peak([x, x], sampleRate: rate)
            print(String(format: "[T76] fs/4 at 45° @ %.0f Hz: sample peak %.2f dBFS, true peak %.2f dBTP (waveform −6.02)",
                         rate, db(sp), db(tp)))
            XCTAssertEqual(db(sp), -9.03, accuracy: 0.05)
            XCTAssertEqual(db(tp), -6.02, accuracy: 0.5)
        }
    }

    /// Low frequencies have no inter-sample overs: true peak = sample peak (within the filter's ripple).
    func testLowFrequencyTruePeakEqualsSamplePeak() {
        for rate in [44_100.0, 48_000, 96_000, 192_000] {
            let x = sine(997, amplitude: 0.5, phase: 0.3, rate: rate)
            let tp = TruePeak.peak([x], sampleRate: rate)
            XCTAssertEqual(db(tp), -6.02, accuracy: 0.2, "\(rate)")
            XCTAssertGreaterThanOrEqual(tp, x.map(abs).max()!, "never below the sample peak")
        }
    }

    /// 2× at 96 kHz: fs/4 at 45° is caught by the half-sample phase; at 192 kHz sample peak only.
    func testHigherRates() {
        let x = sine(24_000, amplitude: 0.5, phase: .pi / 4, rate: 96_000)
        XCTAssertEqual(db(TruePeak.peak([x], sampleRate: 96_000)), -6.02, accuracy: 0.5)
        let y = sine(19_000, amplitude: 0.5, phase: 0.7, rate: 192_000)
        XCTAssertEqual(TruePeak.peak([y], sampleRate: 192_000), y.map(abs).max()!)
    }

    /// The engine's meter: the corrected output's true peak lands in the status next to the sample peak.
    func testIOCycleReportsTruePeak() throws {
        let frames = 512, rate = 48_000.0
        let r = EQRenderer()
        try r.setEQ(StereoEQ(linked: EQSettings(preampDB: 0, filters: [])), immediate: true)
        let inABL = AudioBufferList.allocate(maximumBuffers: 1)
        let outABL = AudioBufferList.allocate(maximumBuffers: 1)
        let tap = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames)
        let out = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames); out.initialize(repeating: 0, count: 2 * frames)
        defer { free(inABL.unsafeMutablePointer); free(outABL.unsafeMutablePointer); tap.deallocate(); out.deallocate() }
        inABL[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * frames), mData: tap)
        outABL[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * frames), mData: out)
        let (keep, body) = CorrectionEngine.makeIOCycleBody(renderer: r, outputChannels: [0, 1], sampleRate: rate,
                                                            tapFirstChannel: 0, tapChannelCount: 2)
        var phase = 0
        for _ in 0..<20 {
            for i in 0..<frames {
                let v = Float(0.5 * sin(2 * .pi * (rate / 4) * Double(phase + i) / rate + .pi / 4))
                tap[2 * i] = v; tap[2 * i + 1] = v
            }
            phase += frames
            body(inABL.unsafePointer, outABL.unsafeMutablePointer, frames)
        }
        let level = try XCTUnwrap(CorrectionEngine.ioCycleStatus(keep).outputLevel)
        print(String(format: "[T76] IO path fs/4 at 45°: sample peak %.2f dBFS, true peak %.2f dBTP",
                     level.maxPeakDBFS, level.maxTruePeakDBTP ?? .nan))
        XCTAssertEqual(level.maxPeakDBFS, -9.03, accuracy: 0.1)
        XCTAssertEqual(level.maxTruePeakDBTP ?? 0, -6.02, accuracy: 0.5)
        XCTAssertEqual(level.truePeakDBTP.count, 2)
    }

    /// Cost per IO buffer: stereo, 512 frames, at 48 kHz (4×) and 96 kHz (2×).
    func testTruePeakCost() {
        let frames = 512
        let data = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames)
        var rng = Noise(seed: 4)
        for i in 0..<(2 * frames) { data[i] = rng.next() * 0.1 }
        let ptrs = UnsafeMutablePointer<EQChannelPointer>.allocate(capacity: 2)
        ptrs[0] = EQChannelPointer(base: data, stride: 2); ptrs[1] = EQChannelPointer(base: data + 1, stride: 2)
        defer { data.deallocate(); ptrs.deallocate() }
        for rate in [48_000.0, 96_000, 192_000] {
            let p = TruePeakProbe(channels: 2, maxFrames: 4096, sampleRate: rate)
            var sink: Float = 0
            let n = 4_000
            let t0 = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<n { sink += p.process(ptrs, count: 2, frames: frames) }
            let per = Double(DispatchTime.now().uptimeNanoseconds - t0) / Double(n)
            let period = Double(frames) / rate * 1e9
            print(String(format: "[perf] %@: true peak 2 ch × 512 frames @ %.0f Hz = %.2f µs/call = %.3f%% of the %.2f ms buffer",
                         EngineTestEnv.isOptimized ? "release" : "debug", rate, per / 1000, 100 * per / period, period / 1e6))
            XCTAssertGreaterThan(sink, 0)
            XCTAssertLessThan(per / period, EngineTestEnv.isOptimized ? 0.01 : 0.5)
        }
    }
}

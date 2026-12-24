import CoreAudio
@_spi(Testing) import RTEngine
import RTCore
import RTProfile
import XCTest

/// T56: band analysis of the live output spectrum and its realtime-safe capture in the IOProc body.
final class T56OutputSpectrumTests: XCTestCase {
    private func sine(_ f: Double, amplitude: Float, rate: Double, count: Int) -> [Float] {
        (0..<count).map { amplitude * Float(sin(2 * .pi * f * Double($0) / rate)) }
    }

    /// Exactly pink (power ∝ 1/f from 15 Hz to 22 kHz, random phases), RMS 0.1.
    private func pink(count: Int, rate: Double, seed: UInt64 = 7) -> [Float] {
        var re = [Double](repeating: 0, count: count), im = re
        var rng = Noise(seed: seed)
        let df = rate / Double(count)
        for k in 1..<(count / 2) {
            let f = Double(k) * df
            guard f >= 15, f <= 22_000 else { continue }
            let mag = 1 / f.squareRoot(), ph = Double(rng.next()) * .pi
            re[k] = mag * cos(ph); im[k] = mag * sin(ph)
            re[count - k] = re[k]; im[count - k] = -im[k]
        }
        let x = FFT.inverse(real: re, imag: im).real
        let rms = (x.reduce(0) { $0 + $1 * $1 } / Double(count)).squareRoot()
        return x.map { Float($0 / rms * 0.1) }
    }

    func testBandCentresAreStandardAndCoverTheAudioBand() {
        let c = SpectrumSnapshot.bandCentres(bandsPerOctave: 6)
        XCTAssertTrue(c.contains { abs($0 - 1000) < 1e-9 })
        XCTAssertLessThan(c.first!, 21); XCTAssertGreaterThan(c.first!, 18)
        XCTAssertGreaterThan(c.last!, 19_000); XCTAssertLessThan(c.last!, 21_000)
        XCTAssertEqual(c.count, 61)
        XCTAssertEqual(SpectrumSnapshot.bandCentres(bandsPerOctave: 3).count, 31)
    }

    func testFFTSizeFollowsTheSampleRate() {
        XCTAssertEqual(SpectrumAnalyzer.fftSize(for: 44_100), 8192)
        XCTAssertEqual(SpectrumAnalyzer.fftSize(for: 48_000), 8192)
        XCTAssertEqual(SpectrumAnalyzer.fftSize(for: 96_000), 16_384)
        XCTAssertEqual(SpectrumAnalyzer.fftSize(for: 192_000), 32_768)
        XCTAssertEqual(SpectrumAnalyzer.bassFFTSize(for: 48_000), 16_384)
        XCTAssertEqual(SpectrumAnalyzer.bassFFTSize(for: 192_000), 32_768)
    }

    func testSineLandsInItsBandAtItsLevel() {
        let a = SpectrumAnalyzer()
        for (rate, f, amp) in [(48_000.0, 1000.0, Float(0.5)), (44_100, 1030, 0.25), (96_000, 980, 1.0), (48_000, 100, 0.1), (48_000, 40, 0.3), (44_100, 5000, 0.7)] {
            let s = a.analyze(samples: sine(f, amplitude: amp, rate: rate, count: 40_000), sampleRate: rate, bandsPerOctave: 6)
            let expected = 20 * log10(Double(amp))
            let i = s.frequencies.indices.min { abs(log2(s.frequencies[$0] / f)) < abs(log2(s.frequencies[$1] / f)) }!
            // Below ~100 Hz the bass window's main lobe is wider than a 1/6-octave band (the price of a faster low
            // end): the tone reads a little low in its own band and leaks further into the bands around it.
            let narrow = f < 100
            XCTAssertEqual(s.levelsDB[i], expected, accuracy: narrow ? 1.5 : 0.25, "\(f) Hz at \(rate)")
            XCTAssertEqual(s.peak?.frequency, s.frequencies[i])
            // Every band more than one band away is far down (Hann leakage).
            for j in s.levelsDB.indices where abs(j - i) > 1 {
                XCTAssertLessThan(s.levelsDB[j], expected - (narrow ? 30 : 40), "band \(s.frequencies[j]) for \(f) Hz at \(rate)")
            }
        }
    }

    func testPinkNoiseIsFlatPerOctave() {
        let rate = 48_000.0, n = 1 << 19
        let x = pink(count: n, rate: rate)
        let a = SpectrumAnalyzer()
        let size = SpectrumAnalyzer.bassFFTSize(for: rate)
        var sum: [Double] = [], centres: [Double] = [], windows = 0
        var end = size
        while end <= n {
            let b = a.bandPowers(samples: Array(x[(end - size)..<end]), sampleRate: rate, bandsPerOctave: 6)
            if sum.isEmpty { sum = b.power; centres = b.centres } else { for i in sum.indices { sum[i] += b.power[i] } }
            windows += 1
            end += size / 2
        }
        XCTAssertGreaterThan(windows, 20)
        // Groups of six 1/6-octave bands = octaves; every octave from ≈ 31 Hz to ≈ 16 kHz within ±1 dB of their mean.
        var octaves: [(f: Double, db: Double)] = []
        var i = centres.firstIndex { $0 >= 28 }!
        while i + 6 <= centres.count, centres[i + 5] <= 16_500 {
            let p = sum[i..<(i + 6)].reduce(0, +) / Double(windows)
            octaves.append(((centres[i] * centres[i + 5]).squareRoot(), 10 * log10(p)))
            i += 6
        }
        XCTAssertGreaterThanOrEqual(octaves.count, 9)
        let mean = octaves.map(\.db).reduce(0, +) / Double(octaves.count)
        for o in octaves { XCTAssertEqual(o.db, mean, accuracy: 1.0, "octave at \(Int(o.f)) Hz: \(octaves.map { String(format: "%.0f:%.2f", $0.f, $0.db) })") }
    }

    func testSilenceReadsTheFloor() {
        let s = SpectrumAnalyzer().analyze(samples: [Float](repeating: 0, count: 10_000), sampleRate: 48_000, bandsPerOctave: 6)
        XCTAssertTrue(s.levelsDB.allSatisfy { $0 == SpectrumSnapshot.floorDB })
        let empty = SpectrumAnalyzer().analyze(samples: [], sampleRate: 48_000, bandsPerOctave: 3)
        XCTAssertTrue(empty.levelsDB.allSatisfy { $0 == SpectrumSnapshot.floorDB })
    }

    // MARK: Ring

    func testRingCopiesTheNewestFramesAndTreatsStaleDataAsSilence() {
        let ring = SpectrumRing()
        ring.arm()
        ring.writeForTesting((0..<1000).map(Float.init))
        let out = UnsafeMutablePointer<Float>.allocate(capacity: 600)
        defer { out.deallocate() }
        XCTAssertTrue(ring.copyLatest(into: out, count: 600, lag: 0))
        XCTAssertEqual(out[0], 400); XCTAssertEqual(out[599], 999)
        XCTAssertTrue(ring.copyLatest(into: out, count: 600, lag: 100))
        XCTAssertEqual(out[599], 899)
        // Ask for more than was written: zero-filled in front.
        XCTAssertTrue(ring.copyLatest(into: out, count: 600, lag: 500))
        XCTAssertEqual(out[99], 0); XCTAssertEqual(out[100], 0); XCTAssertEqual(out[101], 1); XCTAssertEqual(out[599], 499)
        // Re-arming after the producer stopped (deadline passed) marks what is in the ring stale.
        ring.arm(now: .max - 1)   // pretend the previous deadline expired long ago
        XCTAssertTrue(ring.copyLatest(into: out, count: 600, lag: 0))
        XCTAssertTrue((0..<600).allSatisfy { out[$0] == 0 })
    }

    func testIOCycleWritesTheCorrectedOutputOnlyWhilePolled() throws {
        let frames = 512, rate = 48_000.0
        let r = EQRenderer()
        // Flat EQ with −6 dB preamp: the spectrum must show the corrected (quieter) output, not the tap.
        try r.setEQ(StereoEQ(linked: EQSettings(preampDB: -6, filters: [])), immediate: true)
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
        func cycle() {
            for i in 0..<frames {
                let v = Float(0.5 * sin(2 * .pi * 1000 * Double(phase + i) / rate))
                tap[2 * i] = v; tap[2 * i + 1] = v
            }
            phase += frames
            body(inABL.unsafePointer, outABL.unsafeMutablePointer, frames)
        }
        for _ in 0..<10 { cycle() }
        let ring = (keep as AnyObject)
        let analyzer = SpectrumAnalyzer()
        // Not polled yet: nothing captured, the first poll reads silence.
        let first = CorrectionEngine.ioCycleSpectrum(ring, analyzer: analyzer)
        XCTAssertTrue(first?.levelsDB.allSatisfy { $0 == SpectrumSnapshot.floorDB } ?? false)
        for _ in 0..<70 { cycle() }   // 35840 frames > long window + lag
        let s = try XCTUnwrap(CorrectionEngine.ioCycleSpectrum(ring, analyzer: analyzer))
        XCTAssertEqual(s.peak?.frequency ?? 0, 1000, accuracy: 1e-6)
        XCTAssertEqual(s.peak?.levelDB ?? 0, 20 * log10(0.5) - 6, accuracy: 0.3)
    }

    /// The IOProc body with the spectrum capture armed makes no Swift runtime allocation/ARC calls, while another
    /// thread keeps polling (arming + copying + analysing) as the UI does.
    func testIOCycleWithSpectrumCaptureIsRealtimeSafe() throws {
        let probe = RuntimeProbe.shared
        try XCTSkipUnless(probe.available, "Swift runtime instrumentation hooks not found")
        let frames = 512
        let r = EQRenderer()
        try r.setEQ(StereoEQ(linked: TestProfiles.tenBand), immediate: true)
        let inABL = AudioBufferList.allocate(maximumBuffers: 1)
        let outABL = AudioBufferList.allocate(maximumBuffers: 1)
        let tap = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames)
        var rng = Noise(seed: 3)
        for i in 0..<(2 * frames) { tap[i] = rng.next() * 0.1 }
        let out = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames); out.initialize(repeating: 0, count: 2 * frames)
        defer { free(inABL.unsafeMutablePointer); free(outABL.unsafeMutablePointer); tap.deallocate(); out.deallocate() }
        inABL[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * frames), mData: tap)
        outABL[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * frames), mData: out)
        let (keep, body) = CorrectionEngine.makeIOCycleBody(renderer: r, outputChannels: [0, 1], sampleRate: 48_000,
                                                            tapFirstChannel: 0, tapChannelCount: 2)
        let input = inABL.unsafePointer, output = outABL.unsafeMutablePointer
        let analyzer = SpectrumAnalyzer()
        _ = CorrectionEngine.ioCycleSpectrum(keep, analyzer: analyzer)
        body(input, output, frames)
        let stop = UnsafeMutablePointer<Int>.allocate(capacity: 1); stop.initialize(to: 0)
        defer { stop.deallocate() }
        let polls = UnsafeMutablePointer<Int>.allocate(capacity: 1); polls.initialize(to: 0)
        defer { polls.deallocate() }
        let reader = Thread {
            while stop.pointee == 0 {
                _ = CorrectionEngine.ioCycleSpectrum(keep, analyzer: analyzer)
                polls.pointee += 1
                usleep(200)
            }
        }
        reader.start()
        let counts = probe.measure { for _ in 0..<3_000 { body(input, output, frames) } }
        stop.pointee = 1
        while !reader.isFinished { usleep(1000) }
        let s = CorrectionEngine.ioCycleSpectrum(keep, analyzer: analyzer)
        withExtendedLifetime(keep) {}
        print("[rt-safety] IOProc body + spectrum capture ×3000, \(polls.pointee) concurrent polls (\(EngineTestEnv.isOptimized ? "release" : "debug")): allocs \(counts.allocs), retains \(counts.retains), releases \(counts.releases)")
        XCTAssertGreaterThan(polls.pointee, 0)
        XCTAssertGreaterThan(s?.peak?.levelDB ?? -200, -60, "capture ran")
        XCTAssertEqual(counts.allocs, 0)
        if EngineTestEnv.isOptimized {
            XCTAssertEqual(counts.retains, 0)
            XCTAssertEqual(counts.releases, 0)
        } else {
            XCTAssertLessThanOrEqual(counts.retains, 2 * 3_000)
        }
    }
}

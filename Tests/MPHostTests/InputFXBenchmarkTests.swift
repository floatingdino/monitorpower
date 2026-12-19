import AudioToolbox
import Foundation
import MPAudio
import MPEngine
@testable import MPHost
import XCTest

/// Microphone FX / listen-back benchmark: DSP cost of `InputFXRenderer.cycle` (the real IOProc body) per IO cycle and
/// the renderer's own algorithmic latency, for typical strip/send setups at several IO buffer sizes.
///
/// Opt-in (timing numbers are meaningless in a debug build or under parallel load):
///
///     MP_BENCH=1 swift test -c release -Xswiftc -enable-testing --filter InputFXBenchmarkTests
///
/// Prints one line per scenario: median / p99 ns per cycle and the median as % of the cycle's real-time budget.
final class InputFXBenchmarkTests: XCTestCase {
    let rate = 48_000.0

    struct Result {
        var name: String
        var block: Int
        var medianNs: Double
        var p99Ns: Double
        var budgetPct: Double { medianNs / (Double(block) / 48_000 * 1e9) * 100 }
    }

    private func requireBench() throws {
        guard ProcessInfo.processInfo.environment["MP_BENCH"] != nil else { throw XCTSkip("set MP_BENCH=1 to run benchmarks") }
    }

    private func chain(width: Int, limiter: Bool) throws -> PluginChain {
        let c = PluginChain(format: InsertFormat(sampleRate: rate, channelCount: width), maxFrames: InputFXRenderer.sliceFrames,
                            loadingPolicy: .inProcess)
        try c.addPluginSync(.Apple.nBandEQ).configurePeak(frequency: 2_000, gainDB: -3)
        if limiter { _ = try c.addPluginSync(.Apple.peakLimiter) }
        return c
    }

    /// Listen-back: headphones (stereo, panned) + processed mic for other apps (mono bus).
    private func listenBackSends() -> [InputStripProcessor.Send] {
        [.init(routeID: UUID(), outputChannels: [0, 1], appliesPan: true, levelDB: -6),
         .init(routeID: UUID(), outputChannels: [2], appliesPan: false)]
    }

    private func scenarios() throws -> [(String, () throws -> [InputStripProcessor])] {
        [
            ("1 mono, no FX, 2 sends", { [InputStripProcessor(stripID: UUID(), layout: .mono(channel: 0), sends: self.listenBackSends())] }),
            ("1 mono, EQ, 2 sends", { [InputStripProcessor(stripID: UUID(), layout: .mono(channel: 0),
                                                          chain: try self.chain(width: 1, limiter: false), sends: self.listenBackSends())] }),
            ("1 mono, EQ+limiter, 2 sends", { [InputStripProcessor(stripID: UUID(), layout: .mono(channel: 0),
                                                                  chain: try self.chain(width: 1, limiter: true), sends: self.listenBackSends())] }),
            ("8 mono, no FX, 1 send", { (0..<8).map { c in
                InputStripProcessor(stripID: UUID(), layout: .mono(channel: c),
                                    sends: [.init(routeID: UUID(), outputChannels: [0, 1], appliesPan: true)])
            } }),
        ]
    }

    /// Times `cycles` IO cycles of `block` frames through the renderer's IOProc body (8 in / 4 out, interleaved).
    private func time(_ procs: [InputStripProcessor], block: Int, cycles: Int = 20_000) throws -> (median: Double, p99: Double) {
        for p in procs { try p.prepare(sampleRate: rate) }
        let r = InputFXRenderer(sampleRate: rate)
        r.setStrips(procs)
        let inCh = 8, outCh = 4
        let inData = UnsafeMutablePointer<Float>.allocate(capacity: inCh * block); defer { inData.deallocate() }
        let outData = UnsafeMutablePointer<Float>.allocate(capacity: outCh * block); defer { outData.deallocate() }
        var phase = 0.0
        var inABL = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: UInt32(inCh), mDataByteSize: UInt32(4 * inCh * block), mData: inData))
        var outABL = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: UInt32(outCh), mDataByteSize: UInt32(4 * outCh * block), mData: outData))
        var tin = AudioTimeStamp(); tin.mFlags = .sampleTimeValid
        var tout = AudioTimeStamp(); tout.mFlags = .sampleTimeValid
        var samples = [Double](repeating: 0, count: cycles)
        var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
        let toNs = Double(tb.numer) / Double(tb.denom)
        for k in -500..<cycles {   // 500 warm-up cycles
            for i in 0..<block {
                let v = Float(0.25 * sin(phase)); phase += 2 * .pi * 997 / rate
                for c in 0..<inCh { inData[i * inCh + c] = v }
            }
            let t0 = mach_absolute_time()
            r.cycle(input: &inABL, inputTime: &tin, output: &outABL, outputTime: &tout)
            let dt = Double(mach_absolute_time() - t0) * toNs
            if k >= 0 { samples[k] = dt }
            tin.mSampleTime += Double(block); tout.mSampleTime += Double(block)
        }
        samples.sort()
        return (samples[cycles / 2], samples[cycles * 99 / 100])
    }

    func testBenchmarkRendererCost() throws {
        try requireBench()
        var results: [Result] = []
        for (name, make) in try scenarios() {
            for block in [32, 64, 128] {
                let (m, p) = try time(try make(), block: block)
                results.append(Result(name: name, block: block, medianNs: m, p99Ns: p))
            }
        }
        print("\nInputFX renderer cost (48 kHz)")
        print("scenario                          block   median ns    p99 ns   % budget")
        for r in results {
            print(r.name.padding(toLength: 32, withPad: " ", startingAt: 0) + String(format: " %6d %11.0f %9.0f %9.2f", r.block, r.medianNs, r.p99Ns, r.budgetPct))
        }
    }

    /// Algorithmic latency of the renderer (impulse in → first output sample), with and without a latent chain.
    /// Not timing-sensitive, so it also runs without MP_BENCH as a guard: the renderer itself must add 0 frames.
    func testRendererAddsNoLatencyBeyondTheChain() throws {
        func delay(_ p: InputStripProcessor) throws -> Int {
            try p.prepare(sampleRate: rate)
            let r = InputFXRenderer(sampleRate: rate)
            r.setStrips([p])
            var x = [Float](repeating: 0, count: 4_096); x[1_000] = 1
            let y = r.renderOffline(input: [x], outputChannels: 1, block: 64)[0]
            let peak = y.indices.max { abs(y[$0]) < abs(y[$1]) }!
            return peak - 1_000
        }
        let send = [InputStripProcessor.Send(routeID: UUID(), outputChannels: [0], appliesPan: false)]
        XCTAssertEqual(try delay(InputStripProcessor(stripID: UUID(), layout: .mono(channel: 0), sends: send)), 0)
        let latent = try chain(width: 1, limiter: true)
        let p = InputStripProcessor(stripID: UUID(), layout: .mono(channel: 0), chain: latent, sends: send)
        try p.prepare(sampleRate: rate)
        let d = try delay(p)
        XCTAssertEqual(d, p.latencyFrames, "renderer delay = reported chain latency")
        if ProcessInfo.processInfo.environment["MP_BENCH"] != nil {
            print("InputFX algorithmic latency: no FX 0 frames; EQ+limiter \(d) frames (\(String(format: "%.2f", Double(d) / rate * 1000)) ms)")
        }
    }
}

/// Live listen-back path latency on real hardware, as the HAL reports it (IO delta + device/stream latencies + chain).
/// Writes only silence (every send disabled), so nothing is audible. Opt-in:
///
///     MP_BENCH_LIVE="Scarlett" swift test -c release -Xswiftc -enable-testing --filter InputFXLiveLatencyBenchmark
///
/// The value is a substring of the interface's name; it is used as both input and output (mic → its own headphone
/// out, the usual listen-back setup), plus the processed-mic path (interface → MonitorPower Mic) when the driver is in.
final class InputFXLiveLatencyBenchmark: XCTestCase {
    func testBenchmarkLiveListenBackLatency() throws {
        guard let needle = ProcessInfo.processInfo.environment["MP_BENCH_LIVE"] else { throw XCTSkip("set MP_BENCH_LIVE=<device name>") }
        guard let dev = try AudioDevice.all().first(where: { $0.name.contains(needle) && $0.inputChannels > 0 && $0.outputChannels > 0 })
        else { throw XCTSkip("no duplex device matching \(needle)") }
        var outputs = [(label: "\(dev.name) → own outputs", uid: dev.uid, physical: true)]
        if AudioDevice.lookup(uid: MonitorPowerVirtualDevice.micFeedUID) != nil {
            outputs.append(("\(dev.name) → MonitorPower Mic", MonitorPowerVirtualDevice.micFeedUID, false))
        }
        print("\nLive listen-back latency (HAL-reported, silent)")
        print("path                                        req   buf    rate   ioΔ   devIn devOut  total ms   load")
        for o in outputs {
            for req in [32, 64, 128, 256] {
                let p = InputStripProcessor(stripID: UUID(), layout: .mono(channel: 0),
                                            sends: [.init(routeID: UUID(), outputChannels: [0], appliesPan: false, enabled: false)])
                let e = InputFXEngine(configuration: .init(inputDeviceUID: dev.uid, outputDeviceUID: o.uid, ioBufferFrames: req,
                                                           allowPhysicalOutput: o.physical), strips: [p])
                do { try e.start() } catch { print("\(o.label) @\(req): \(error)"); continue }
                usleep(500_000)
                let s = e.status
                e.stop()
                print(o.label.padding(toLength: 42, withPad: " ", startingAt: 0) + String(format: " %5d %5d %7.0f %5d %5d %6d %9.2f %6.4f", req, s.bufferFrames, s.sampleRate,
                             s.ioDeltaFrames, s.inputDeviceFrames, s.outputDeviceFrames,
                             Double(s.pathFrames) / max(1, s.sampleRate) * 1000, s.callbackLoad))
            }
        }
    }
}

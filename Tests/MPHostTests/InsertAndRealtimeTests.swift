import AudioToolbox
import Foundation
import MPCore
import MPEngine
import MPProfile
@testable import MPHost
import XCTest

/// Output-path insert composed with MPEngine's EQRenderer, plugin UI models, and realtime-safety probes.
final class InsertAndRealtimeTests: XCTestCase {
    let rate = 48_000.0

    private func eqRenderer(_ eq: EQSettings) throws -> EQRenderer {
        var cfg = EQRenderer.Configuration()
        cfg.transitionSeconds = 0
        let r = EQRenderer(configuration: cfg, sampleRate: rate)
        try r.setEQ(StereoEQ(linked: eq), immediate: true)
        return r
    }

    func testPostEQInsertComposesWithEQRenderer() throws {
        // EQ: +6 dB peak at 1 kHz. Post insert: AUNBandEQ −6 dB at 1 kHz with the same shape is not identical
        // (different filter designs), so check levels at the centre and the exact composition against manual order.
        let eq = EQSettings(preampDB: -3, filters: [PEQFilter(kind: .peaking, frequency: 1_000, gainDB: 6, q: 1.41)])
        let chain = PluginChain(format: InsertFormat(sampleRate: rate, channelCount: 2), maxFrames: 512, loadingPolicy: .inProcess)
        let nb = try chain.addPluginSync(.Apple.nBandEQ)
        try nb.configurePeak(frequency: 1_000, gainDB: -6, bandwidthOctaves: 1)
        let composer = EQInsertComposer(renderer: try eqRenderer(eq), post: chain)
        try composer.prepare(sampleRate: rate, channels: 2, maxFrames: 512)
        let input = Sig.sine(1_000, amp: 0.1, frames: 48_000)
        var x = [input, input]
        composer.process(&x)
        let total = Sig.db(Sig.toneAmplitude(x[0][24_000...], f: 1_000) / 0.1)
        print("[insert] EQ(+6 −3 preamp) → AUNBandEQ(−6) at 1 kHz: \(total) dB (expected −3)")
        XCTAssertEqual(total, -3, accuracy: 0.05)

        // Composition == running the EQ, then the chain, by hand.
        let chain2 = PluginChain(format: InsertFormat(sampleRate: rate, channelCount: 2), maxFrames: 512, loadingPolicy: .inProcess)
        try chain2.addPluginSync(.Apple.nBandEQ).configurePeak(frequency: 1_000, gainDB: -6, bandwidthOctaves: 1)
        let ref = try eqRenderer(eq)
        let noise = Sig.noise(30_000, amp: 0.2, seed: 5)
        var a = [noise, noise]
        let composer2 = EQInsertComposer(renderer: try eqRenderer(eq), post: chain2)
        try composer2.prepare(sampleRate: rate, channels: 2, maxFrames: 512)
        let chain3 = PluginChain(format: InsertFormat(sampleRate: rate, channelCount: 2), maxFrames: 512, loadingPolicy: .inProcess)
        try chain3.addPluginSync(.Apple.nBandEQ).configurePeak(frequency: 1_000, gainDB: -6, bandwidthOctaves: 1)
        try chain3.prepare(format: InsertFormat(sampleRate: rate, channelCount: 2), maxFrames: 512)
        // Warm both paths up with silence so parameter ramps (and the composer's re-prepare) settle identically.
        var z1 = [[Float](repeating: 0, count: 9_600), [Float](repeating: 0, count: 9_600)]
        var z2 = z1
        composer2.process(&z1)
        ref.process(&z2); chain3.processOffline(&z2)
        composer2.process(&a)
        var b = [noise, noise]
        ref.process(&b)
        chain3.processOffline(&b)
        let diff = zip(a[0], b[0]).map { abs($0 - $1) }.max() ?? 1
        XCTAssertLessThan(diff, 1e-6, "composer == EQ then chain")
        XCTAssertEqual(composer.latencyFrames, chain.latencyFrames)
    }

    func testPreEQInsertAndLatencySum() throws {
        // Pre insert: AUDelay 100 % wet 5 ms; EQ flat with −6 dB preamp. Impulse → arrives after 240 frames at −6 dB.
        let chain = PluginChain(format: InsertFormat(sampleRate: rate, channelCount: 1), maxFrames: 256, loadingPolicy: .inProcess)
        let d = try chain.addPluginSync(.Apple.delay)
        try d.setValue(100, for: PluginSlot.P.delayWetDry)
        try d.setValue(0.005, for: PluginSlot.P.delayTime)
        try d.setValue(0, for: PluginSlot.P.delayFeedback)
        try d.setValue(23_000, for: PluginSlot.P.delayLopass)
        let lim = try chain.addPluginSync(.Apple.peakLimiter)
        let composer = EQInsertComposer(renderer: try eqRenderer(EQSettings(preampDB: -6)), pre: chain)
        try composer.prepare(sampleRate: rate, channels: 1, maxFrames: 256)
        var warm = [[Float](repeating: 0, count: 9_600)]
        composer.process(&warm)
        var x = [Sig.impulse(4_800, at: 10, amp: 0.25)]
        composer.process(&x)
        let idx = x[0].indices.max { abs(x[0][$0]) < abs(x[0][$1]) }!
        let limLatency = lim.latencyFrames(sampleRate: rate)
        print("[pre-insert] impulse at +\(idx - 10) (delay 240 + limiter latency \(limLatency)); composer latency \(composer.latencyFrames)")
        XCTAssertEqual(idx - 10, 240 + limLatency, accuracy: 3)
        XCTAssertEqual(composer.latencyFrames, limLatency + d.latencyFrames(sampleRate: rate))
    }

    func testEQRendererInsertAndMeters() throws {
        let r = try eqRenderer(EQSettings(preampDB: -6))
        let ins = EQRendererInsert(renderer: r)
        try ins.prepare(format: InsertFormat(sampleRate: rate, channelCount: 1), maxFrames: 512)
        var x = Sig.sine(500, amp: 0.5, frames: 512)
        x.withUnsafeMutableBufferPointer { b in
            var p = EQChannelPointer(base: b.baseAddress!, stride: 1)
            ins.process(&p, channelCount: 1, frameCount: 512)
        }
        XCTAssertEqual(Double(Sig.peak(x[...])), 0.25, accuracy: 0.01)
        let m = LevelMeters(channels: 1)
        x.withUnsafeMutableBufferPointer { m.accumulate(channel: 0, EQChannelPointer(base: $0.baseAddress!, stride: 1), frames: 512) }
        let lv = m.read()[0]
        XCTAssertEqual(lv.peakDB, Sig.db(0.25), accuracy: 0.1)
        XCTAssertEqual(lv.rmsDB, Sig.db(0.25 / sqrt(2)), accuracy: 0.2)
        XCTAssertEqual(m.read()[0].peakDB, -200, "peak-hold resets on read")
    }

    // MARK: Plugin UI (constructed, never shown)

    func testGenericParameterModelAndCustomViewRequest() throws {
        let slot = try PluginSlot.loadSync(.Apple.nBandEQ, policy: .inProcess)
        let model = GenericParameterViewModel(slot: slot)
        XCTAssertFalse(model.rows.isEmpty)
        let addr = PluginSlot.P.nbGain(0)
        model.set(4.5, for: addr)
        XCTAssertEqual(try slot.value(of: addr), 4.5, accuracy: 1e-4)
        XCTAssertTrue(model.rows.first { $0.id == addr }?.display.contains("dB") ?? false)
        // Changes from elsewhere propagate into the model.
        try slot.setValue(-2, for: addr)
        let deadline = Date().addingTimeInterval(2)
        while (model.rows.first { $0.id == addr }?.info.value ?? 0) != -2 && Date() < deadline { usleep(10_000) }
        XCTAssertEqual(model.rows.first { $0.id == addr }?.info.value ?? 0, -2, accuracy: 1e-4)

        // Ask for the editor (custom or generic) without putting anything on screen.
        let exp = expectation(description: "ui")
        nonisolated(unsafe) var kind = ""
        slot.requestUserInterface { ui in
            switch ui {
            case let .custom(vc): kind = "custom \(type(of: vc))"
            case let .generic(m): kind = "generic \(m.rows.count) rows"
            case .unavailable: kind = "unavailable"
            }
            exp.fulfill()
        }
        wait(for: [exp], timeout: 10)
        print("[ui] AUNBandEQ editor: \(kind)")
        XCTAssertFalse(kind.isEmpty)
        XCTAssertNotEqual(kind, "unavailable")
        let missing = PluginSlot.unavailable(.Apple.delay, name: "x", reason: "gone", state: nil)
        let exp2 = expectation(description: "ui2")
        missing.requestUserInterface { ui in
            if case .unavailable = ui { exp2.fulfill() }
        }
        wait(for: [exp2], timeout: 5)
        let vc = MainActor.assumeIsolated { () -> Int in
            let v = GenericParameterViewController(model: model)
            _ = v.view    // loads the view hierarchy off-screen; no window
            return v.controlCount
        }
        XCTAssertGreaterThan(vc, 0)
    }

    // MARK: Realtime safety

    func testChainRenderPathDoesNotAllocateOrTouchSwiftARC() throws {
        let probe = RuntimeProbe.shared
        try XCTSkipUnless(probe.available, "Swift runtime instrumentation hooks not found")
        let sanity = probe.measure { let a = [Int](repeating: 1, count: 64 + Int.random(in: 0..<2)); XCTAssertFalse(a.isEmpty) }
        XCTAssertGreaterThan(sanity.allocs, 0)

        let chain = PluginChain(format: InsertFormat(sampleRate: rate, channelCount: 2), maxFrames: 512, loadingPolicy: .inProcess)
        try chain.addPluginSync(.Apple.nBandEQ).configurePeak(frequency: 1_000, gainDB: 3)
        let lim = try chain.addPluginSync(.Apple.peakLimiter)
        lim.mix = 0.7
        let extra = try PluginSlot.loadSync(.Apple.highPass, policy: .inProcess)
        let frames = 512
        let data = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames)
        defer { data.deallocate() }
        let noise = Sig.noise(2 * frames, amp: 0.1)
        data.initialize(from: noise, count: 2 * frames)
        let ptrs = UnsafeMutablePointer<EQChannelPointer>.allocate(capacity: 2)
        defer { ptrs.deallocate() }
        for c in 0..<2 { (ptrs + c).initialize(to: EQChannelPointer(base: data + c, stride: 2)) }   // interleaved
        chain.process(ptrs, channelCount: 2, frameCount: frames)   // warm-up
        let stop = StopFlag()
        let control = Thread {
            var k = 0
            while !stop.isSet {
                if k % 2 == 0 { try? chain.insert(extra) } else { chain.remove(id: extra.id) }
                chain.slots.first?.isBypassed = k % 5 == 2
                k += 1
                usleep(400)
            }
        }
        control.start()
        let counts = probe.measure {
            for _ in 0..<3_000 {
                chain.process(ptrs, channelCount: 2, frameCount: frames)
                data.update(from: noise, count: 2 * frames)
            }
        }
        stop.set()
        while !control.isFinished { usleep(1_000) }
        let errs = chain.slots.reduce(0) { $0 + $1.renderErrorCount }
        print("[rt-safety] PluginChain.process ×3000 (2 AUs + live edits): swift allocs \(counts.allocs), retains \(counts.retains), "
              + "releases \(counts.releases); render errors \(errs) (\(HostTestEnv.isOptimized ? "release" : "debug"))")
        XCTAssertEqual(counts.allocs, 0)
        if HostTestEnv.isOptimized {
            XCTAssertEqual(counts.retains, 0)
            XCTAssertEqual(counts.releases, 0)
        } else {
            // Unoptimised code retains/releases guaranteed references around calls (never allocates or frees);
            // release is the shipping configuration and is asserted to be exactly zero.
            XCTAssertEqual(counts.retains, counts.releases)
        }
        XCTAssertEqual(errs, 0)
    }

    func testPassthroughIOBodyIsRealtimeSafeAndMapsChannels() throws {
        let probe = RuntimeProbe.shared
        try XCTSkipUnless(probe.available, "Swift runtime instrumentation hooks not found")
        let engine = PassthroughEngine(configuration: .init(inputDeviceUID: "none", inputChannels: [1],
                                                            outputDeviceUID: "none", outputChannels: [0, 1], gainDB: -6))
        let r = EQRenderer(configuration: .init(maxChannels: 1), sampleRate: rate)
        let chain = PluginChain(format: InsertFormat(sampleRate: rate, channelCount: 1), maxFrames: 1024, loadingPolicy: .inProcess)
        try chain.addPluginSync(.Apple.nBandEQ).configurePeak(frequency: 1_000, gainDB: 0)
        let rs = try PassthroughEngine.makeRenderBody(inputChannels: [1], outputChannels: [0, 1],
                                                      inserts: [chain, EQRendererInsert(renderer: r)], sampleRate: rate,
                                                      maxFrames: 1024, engine: engine)
        let body = rs.makeBlock()
        // Device-style interleaved buffers: 2 input channels, 2 output channels, 256 frames.
        let frames = 256
        let inData = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames)
        let outData = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames)
        defer { inData.deallocate(); outData.deallocate() }
        for i in 0..<frames { inData[2 * i] = 0.9; inData[2 * i + 1] = 0.5 }   // ch0 = 0.9, ch1 = 0.5 (DC)
        var inABL = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * frames), mData: inData))
        var outABL = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * frames), mData: outData))
        var tin = AudioTimeStamp(); tin.mFlags = .sampleTimeValid; tin.mSampleTime = 1000
        var tout = AudioTimeStamp(); tout.mFlags = .sampleTimeValid; tout.mSampleTime = 1000 + 384
        for _ in 0..<40 { body(&inABL, &tin, &outABL, &tout) }   // settle the gain ramp
        // Input ch 1 (0.5) at −6 dB to both outputs. NBandEQ at 0 dB passes DC.
        XCTAssertEqual(outData[2 * (frames - 1)], 0.5 * Float(pow(10, -6.0 / 20)), accuracy: 2e-3)
        XCTAssertEqual(outData[2 * (frames - 1) + 1], outData[2 * (frames - 1)])
        XCTAssertEqual(rs.stats.pointee.ioDelta, 384)
        engine.isMuted = true
        for _ in 0..<40 { body(&inABL, &tin, &outABL, &tout) }
        XCTAssertEqual(outData[2 * (frames - 1)], 0, "muted ramps to exact silence")
        engine.isMuted = false
        let counts = probe.measure {
            for k in 0..<2_000 {
                if k % 100 == 0 { engine.gainDB = Double(-(k % 7)) }
                body(&inABL, &tin, &outABL, &tout)
            }
        }
        let build = HostTestEnv.isOptimized ? "release" : "debug"
        print("[rt-safety] passthrough IO body ×2000 (chain + EQ): swift allocs \(counts.allocs), retains \(counts.retains), releases \(counts.releases) (\(build))")
        XCTAssertEqual(counts.allocs, 0)
        if HostTestEnv.isOptimized {
            XCTAssertEqual(counts.retains, 0)
            XCTAssertEqual(counts.releases, 0)
        } else {
            // Unoptimised builds retain/release guaranteed references around calls (never allocate/free).
            XCTAssertEqual(counts.retains, counts.releases)
        }
    }

    func testChainCPUCost() throws {
        let chain = PluginChain(format: InsertFormat(sampleRate: rate, channelCount: 2), maxFrames: 512, loadingPolicy: .inProcess)
        try chain.addPluginSync(.Apple.nBandEQ).configurePeak(frequency: 1_000, gainDB: 3)
        try chain.addPluginSync(.Apple.dynamicsProcessor)
        try chain.addPluginSync(.Apple.peakLimiter)
        let frames = 512
        let data = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames); defer { data.deallocate() }
        let noise = Sig.noise(2 * frames, amp: 0.1)
        data.initialize(from: noise, count: 2 * frames)
        let ptrs = UnsafeMutablePointer<EQChannelPointer>.allocate(capacity: 2); defer { ptrs.deallocate() }
        for c in 0..<2 { (ptrs + c).initialize(to: EQChannelPointer(base: data + c, stride: 2)) }
        for _ in 0..<100 { chain.process(ptrs, channelCount: 2, frameCount: frames); data.update(from: noise, count: 2 * frames) }
        let n = 2_000
        let t0 = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<n { data.update(from: noise, count: 2 * frames); chain.process(ptrs, channelCount: 2, frameCount: frames) }
        let per = Double(DispatchTime.now().uptimeNanoseconds - t0) / Double(n)
        let period = Double(frames) / rate * 1e9
        print(String(format: "[perf] chain (NBandEQ + DynamicsProcessor + PeakLimiter, in-process) stereo 512: %.1f µs/call = %.2f%% of 10.67 ms (%@)",
                     per / 1000, 100 * per / period, HostTestEnv.isOptimized ? "release" : "debug"))
        XCTAssertLessThan(per / period, 0.25)
        XCTAssertEqual(chain.slots.reduce(0) { $0 + $1.renderErrorCount }, 0, "every unit really rendered")
        XCTAssertNotEqual(Array(UnsafeBufferPointer(start: data, count: 2 * frames)), noise)
    }
}

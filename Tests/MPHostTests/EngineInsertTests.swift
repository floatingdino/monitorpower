import AudioToolbox
import CoreAudio
import Foundation
import MPAudio
import MPCore
@_spi(Testing) import MPEngine
import MPProfile
@testable import MPHost
import XCTest

/// T22: PluginChain → MPEngine through `RenderInsert`, the engine's real IOProc body, persistence of the two output
/// roles, and the HostHAL replacement (MPAudio `DuplexIOSession`).
final class EngineInsertTests: XCTestCase {
    let rate = 48_000.0

    private func renderer(_ eq: EQSettings) throws -> EQRenderer {
        var cfg = EQRenderer.Configuration()
        cfg.transitionSeconds = 0
        let r = EQRenderer(configuration: cfg, sampleRate: rate)
        try r.setEQ(StereoEQ(linked: eq), immediate: true)
        return r
    }

    /// Interleaved stereo tap after 2 device inputs; interleaved stereo output.
    private func runCycles(renderer r: EQRenderer, input: [Float], pre: RenderInsert?, post: RenderInsert?,
                           block: Int = 512) -> (out: [Float], status: CorrectionEngine.Status) {
        let frames = input.count
        let inABL = AudioBufferList.allocate(maximumBuffers: 2)
        let outABL = AudioBufferList.allocate(maximumBuffers: 1)
        let dev = UnsafeMutablePointer<Float>.allocate(capacity: 2 * block); dev.initialize(repeating: 0, count: 2 * block)
        let tap = UnsafeMutablePointer<Float>.allocate(capacity: 2 * block)
        let out = UnsafeMutablePointer<Float>.allocate(capacity: 2 * block)
        defer { free(inABL.unsafeMutablePointer); free(outABL.unsafeMutablePointer); dev.deallocate(); tap.deallocate(); out.deallocate() }
        inABL[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * block), mData: dev)
        inABL[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * block), mData: tap)
        outABL[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * block), mData: out)
        let (keep, body) = CorrectionEngine.makeIOCycleBody(renderer: r, outputChannels: [0, 1], sampleRate: rate,
                                                            tapFirstChannel: 2, tapChannelCount: 2, pre: pre, post: post)
        var result = [Float]()
        result.reserveCapacity(frames)
        var pos = 0
        while pos + block <= frames {
            for i in 0..<block { tap[2 * i] = input[pos + i]; tap[2 * i + 1] = input[pos + i] }
            memset(out, 0, 8 * block)
            body(inABL.unsafePointer, outABL.unsafeMutablePointer, block)
            for i in 0..<block { result.append(out[2 * i]) }
            pos += block
        }
        return (result, CorrectionEngine.ioCycleStatus(keep))
    }

    /// EQ (+6 dB peak, −3 dB preamp) → post AUNBandEQ (−6 dB) through the engine's IOProc body = −3 dB at 1 kHz;
    /// a pre chain AUPeakLimiter reports its 96-frame look-ahead in the engine's latency estimate.
    func testPluginChainsRunInsideTheEngineIOBody() throws {
        let fmt = InsertFormat(sampleRate: rate, channelCount: 2)
        let post = PluginChain(format: fmt, maxFrames: 4096, loadingPolicy: .inProcess)
        try post.addPluginSync(.Apple.nBandEQ).configurePeak(frequency: 1_000, gainDB: -6, bandwidthOctaves: 1)
        let pre = PluginChain(format: fmt, maxFrames: 4096, loadingPolicy: .inProcess)
        try pre.addPluginSync(.Apple.peakLimiter)
        let preInsert = pre.makeRenderInsert(), postInsert = post.makeRenderInsert()
        try preInsert.prepare(rate, 2, 4096)
        try postInsert.prepare(rate, 2, 4096)
        let eq = EQSettings(preampDB: -3, filters: [PEQFilter(kind: .peaking, frequency: 1_000, gainDB: 6, q: 1.41)])
        let (out, status) = runCycles(renderer: try renderer(eq), input: Sig.sine(1_000, amp: 0.1, frames: 48_128),
                                      pre: preInsert, post: postInsert)
        let total = Sig.db(Sig.toneAmplitude(out[24_000...], f: 1_000) / 0.1)
        print("[engine-insert] pre limiter + EQ(+6/−3) + post AUNBandEQ(−6) at 1 kHz: \(total) dB; insert latency \(status.latency?.insertFrames ?? -1)")
        XCTAssertEqual(total, -3, accuracy: 0.1)
        XCTAssertEqual(status.latency?.insertFrames, 96)
        XCTAssertEqual(preInsert.currentLatencyFrames, 96)
        XCTAssertEqual(status.outputLevel?.peakDBFS.count, 2)
        XCTAssertGreaterThan(status.outputLevel?.maxPeakDBFS ?? -200, -30)
    }

    func testOutputEffectsPersistMoveAndRestore() async throws {
        let fx = OutputEffects(pre: PluginChain(loadingPolicy: .inProcess), post: PluginChain(loadingPolicy: .inProcess))
        XCTAssertNil(fx.engineInserts().pre)
        XCTAssertNil(fx.engineInserts().post)
        XCTAssertTrue(fx.needsReinstall)
        let eq = try fx.post.addPluginSync(.Apple.nBandEQ)
        try eq.configurePeak(frequency: 2_000, gainDB: -4)
        eq.mix = 0.5
        let lim = try fx.post.addPluginSync(.Apple.peakLimiter)
        lim.isBypassed = true
        XCTAssertNotNil(fx.engineInserts().post)
        XCTAssertEqual(fx.position(of: lim.id), .postEQ)
        try fx.move(slotID: lim.id, to: .preEQ)
        XCTAssertEqual(fx.position(of: lim.id), .preEQ)
        XCTAssertEqual(fx.allSlots.map(\.slot.id), [lim.id, eq.id])
        XCTAssertTrue(fx.chain(.preEQ).slot(id: lim.id)?.isBypassed ?? false, "moving keeps bypass")

        var profile = Profile(name: "Room")
        try fx.save(into: &profile)
        XCTAssertNotNil(try profile.pluginChainState(role: PluginChainState.Role.outputPreEQ))
        XCTAssertEqual(try profile.pluginChainState(role: PluginChainState.Role.outputPostEQ)?.slots.first?.mix, 0.5)
        let data = try JSONEncoder().encode(profile)
        let decoded = try JSONDecoder().decode(Profile.self, from: data)
        let (restored, report) = await OutputEffects.restore(from: decoded, policy: .inProcess)
        XCTAssertTrue(report.isComplete)
        XCTAssertEqual(restored.pre.slots.map(\.id), [lim.id])
        XCTAssertEqual(restored.post.slots.map(\.id), [eq.id])
        XCTAssertEqual(restored.post.slots.first?.mix, 0.5)

        // Emptying a chain removes its entry.
        fx.pre.remove(id: lim.id)
        try fx.save(into: &profile)
        XCTAssertNil(try profile.pluginChainState(role: PluginChainState.Role.outputPreEQ))
    }

    /// The engine stores inserts while stopped; MPHost's bridge keeps the chain alive through the RenderInsert.
    func testInstallIntoStoppedEngine() throws {
        let engine = CorrectionEngine(configuration: .init(output: .device(uid: "absent"), source: .global(mute: .unmuted)))
        let fx = OutputEffects(pre: PluginChain(loadingPolicy: .inProcess), post: PluginChain(loadingPolicy: .inProcess))
        try fx.pre.addPluginSync(.Apple.nBandEQ)
        fx.install(into: engine)
        XCTAssertFalse(fx.needsReinstall)
        XCTAssertTrue(engine.status.hasPreInsert)
        XCTAssertFalse(engine.status.hasPostInsert)
        try fx.post.addPluginSync(.Apple.peakLimiter)
        XCTAssertTrue(fx.needsReinstall)
    }

    func testVirtualDeviceConstantsAreTheDriverUIDs() {
        XCTAssertEqual(PhysicalOutputGuard(allowPhysicalOutput: true).evaluate(
            OutputDeviceTraits(uid: MonitorPowerVirtualDevice.outputUID, name: "MonitorPower Output", transport: .virtual)).isAllowed, false)
        XCTAssertEqual(PhysicalOutputGuard().evaluate(
            OutputDeviceTraits(uid: MonitorPowerVirtualDevice.micFeedUID, name: "Feed", transport: .virtual)), .allowed)
        XCTAssertEqual(LoudspeakerPolicy().loopsToLoudspeakerUIDs, [MonitorPowerVirtualDevice.outputUID])
    }
}

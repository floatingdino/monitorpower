import CoreAudio
import Foundation
import MPAudio
import MPCore
import MPEngine
import MPProfile
import XCTest

/// Live tests. They never touch the user's audio unless explicitly opted in:
/// * `testLiveTapEQIntoWingSimulator` taps **only this test process's own output to the X32 Simulator** (unmuted,
///   virtual), renders through the EQ to the **Wing Simulator** (virtual) and records Wing's loopback input.
///   Auto-skips when either simulator is absent or the System Audio Recording permission is missing.
/// * `testProductPathGlobalMutedTapToDefaultOutput` is the real product path (global muted tap → default
///   physical output). It runs only with `MP_LIVE_ENGINE_TEST=1`, for a person sitting at the speakers.
final class LiveEngineTests: XCTestCase {

    /// Runs the shared ``LiveSelfTest`` (also behind the app's `--live-selftest`) with no permission wait and no
    /// prompts: a missing permission or missing simulators skip; a measured deviation fails.
    func testLiveTapEQIntoWingSimulator() throws {
        let r = LiveSelfTest.run(options: .init(permissionWaitSeconds: 0, attemptTimeoutSeconds: 3,
                                                requestMicrophoneAccess: false))
        if let e = r.engine {
            print("[live] engine status: rate \(e.sampleRate), tap ch \(e.tapChannels), cycles \(e.cycles), "
                  + "load \(e.callbackLoad) peak \(e.peakCallbackLoad), late \(e.lateCycles), "
                  + "overloads \(e.overloads), added latency \(e.latencyAddedFrames ?? -1) frames")
        }
        for c in r.channels {
            print("[live] ch\(c.channel): lag \(c.lagFrames ?? -1) frames, max |H − analytic| = "
                  + "\(c.maxErrorDB.map { "\($0)" } ?? "n/a") dB (100 Hz–16 kHz, 1/3 oct) \(c.note ?? "")")
        }
        switch r.outcome {
        case .pass: break
        case .skippedNoSimulators: throw XCTSkip(r.message)
        case .permissionMissing: throw XCTSkip(r.message)
        case .fail, .error: XCTFail(r.summary)
        }
    }

    /// Always-on check of the live test's analysis: a synthetic "recording" (EQ'd source, delayed) must give the
    /// right lag and a transfer estimate within 0.05 dB, so a live failure means the audio path, not the maths.
    func testLiveAnalysisOnSyntheticRecording() throws {
        let eq = TestProfiles.speakers
        var rng = LiveSelfTest.Noise(seed: 1234)
        let s = rng.block(144_000, amplitude: 0.1)
        let r = EQRenderer()
        try r.setEQ(StereoEQ(linked: eq), immediate: true)
        var e = [s]
        r.process(&e)
        let rec = [Double](repeating: 0, count: 777) + e[0].map(Double.init)
        let src = s.map(Double.init)
        let lag = try XCTUnwrap(LiveSelfTest.Spectral.bestLag(reference: src, signal: rec, maxLag: 48_000))
        XCTAssertEqual(lag, 777)
        let x = Array(src[24_000..<120_000]), y = Array(rec[(lag + 24_000)..<(lag + 120_000)])
        let (bins, measured) = LiveSelfTest.Spectral.welchMagnitudeDB(
            x: x, y: y, sampleRate: 48_000, at: DSPCheck.logFrequencies(from: 100, to: 16_000, perOctave: 3))
        let analytic = FilterCascade.response(filters: eq.filters, preampDB: eq.preampDB, frequencies: bins, sampleRate: 48_000).magnitudeDB
        let err = zip(measured, analytic).map { abs($0 - $1) }.max()!
        XCTAssertLessThan(err, 0.05)
    }

    /// PRODUCT PATH — global tap, originals muted while the engine runs, corrected audio to the default
    /// (physical) output for `MP_LIVE_ENGINE_SECONDS` (default 10). Uses the default ProfileStore assignments.
    /// Run manually: `MP_LIVE_ENGINE_TEST=1 swift test --filter testProductPathGlobalMutedTapToDefaultOutput`
    func testProductPathGlobalMutedTapToDefaultOutput() throws {
        try XCTSkipUnless(EngineTestEnv.liveEngineOptIn,
                          "Set MP_LIVE_ENGINE_TEST=1 (with someone at the speakers) to run the global muted tap → default output")
        let seconds = Double(ProcessInfo.processInfo.environment["MP_LIVE_ENGINE_SECONDS"] ?? "") ?? 10
        let engine = CorrectionEngine(configuration: .init(output: .followDefault, source: .global(mute: .mutedWhenTapped),
                                                           allowPhysicalOutput: true))
        let resolver = ProfileResolver(store: ProfileStore())
        resolver.attach(to: engine)
        defer { resolver.detach(); engine.stop() }
        try engine.start()
        let t0 = Date()
        var lastCycles = 0
        while Date().timeIntervalSince(t0) < seconds {
            usleep(1_000_000)
            let s = engine.status
            print("[live-product] \(s.phase) \(s.output?.name ?? "-") [\(s.output?.dataSource ?? "")] @\(s.sampleRate) "
                  + "profile \(s.activeProfileID?.uuidString ?? "flat") bypass \(s.bypassed) cycles \(s.cycles) "
                  + "load \(String(format: "%.3f", s.callbackLoad)) late \(s.lateCycles) overloads \(s.overloads) "
                  + "added latency \(s.latency?.addedFrames ?? -1) frames, restarts \(s.restarts)")
            if case .running = s.phase { XCTAssertGreaterThanOrEqual(s.cycles, lastCycles == 0 ? 1 : 0) }
            lastCycles = s.cycles
        }
        XCTAssertEqual(engine.status.phase, .running)
        print("[live-product] decision: \(String(describing: resolver.lastDecision))")
    }
}

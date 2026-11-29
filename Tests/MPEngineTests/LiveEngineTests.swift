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

    func testLiveTapEQIntoWingSimulator() throws {
        guard let wing = EngineTestEnv.wing(), let x32 = EngineTestEnv.x32() else {
            throw XCTSkip("Wing Simulator and X32 Simulator virtual devices are required")
        }
        let perm = AudioPermissions.systemAudioCapture()
        if perm == .denied { throw XCTSkip("System Audio Recording permission is denied for the responsible app") }
        guard AudioPermissions.microphone() == .authorized else {
            throw XCTSkip("Microphone permission needed to record the Wing Simulator input")
        }
        let rate = wing.nominalSampleRate
        guard rate == x32.nominalSampleRate else { throw XCTSkip("simulators run at different rates") }
        _ = try AudioDevice.all()                     // become a HAL client so our pid has a process object
        guard SystemAudioTap.processObject(pid: getpid()) != nil else { throw XCTSkip("no HAL process object for this test") }

        let eq = StereoEQ(left: TestProfiles.speakers, right: TestProfiles.headphonesRight)
        let engine = CorrectionEngine(configuration: .init(
            output: .device(uid: wing.uid),
            source: .processes(pids: [getpid()], deviceUID: x32.uid, stream: 0),
            outputChannels: [0, 1], allowPhysicalOutput: false, firstCycleTimeout: 3))
        try engine.apply(eq: eq)
        do {
            try engine.start()
        } catch let e as CorrectionEngineError {
            if case .systemAudioPermissionMissing = e {
                throw XCTSkip("Live engine path unverified: \(e.description)")
            }
            throw e
        }
        defer { engine.stop() }
        XCTAssertEqual(engine.status.phase, .running)
        XCTAssertEqual(engine.status.output?.uid, wing.uid)

        // Excitation: 3 s of white noise at −20 dBFS on X32 out 1/2 (virtual, inaudible); record Wing in 1/2.
        var rng = Noise(seed: 1234)
        let n = Int(3 * rate)
        let noise = rng.block(n, amplitude: 0.1)
        let recorder = PlayRecordSession(.init(outputDeviceUID: wing.uid, outputChannels: [47], inputDeviceUID: wing.uid,
                                               inputChannels: [0, 1], sampleRate: rate, maxOutputGainDB: -6,
                                               tailSeconds: 0.2, warmupSeconds: 0.05))
        let source = PlayRecordSession(.init(outputDeviceUID: x32.uid, outputChannels: [0, 1], inputDeviceUID: x32.uid,
                                             inputChannels: [0], sampleRate: rate, maxOutputGainDB: -6,
                                             tailSeconds: 0.1, warmupSeconds: 0.05))
        let recResult = Locked<Result<PlayRecordResult, Error>?>(nil)
        let silence = [Float](repeating: 0, count: Int(4 * rate))
        let t = Thread { recResult.mutate { $0 = Result { try recorder.run(signal: silence) } } }
        t.start()
        usleep(300_000)
        _ = try source.run(signal: noise)
        while !t.isFinished { usleep(10_000) }
        let rec = try XCTUnwrap(recResult.value).get()
        let status = engine.status
        print("[live] engine status: rate \(status.sampleRate), tap ch \(status.tapChannels), cycles \(status.cycles), "
              + "load \(status.callbackLoad) peak \(status.peakCallbackLoad), late \(status.lateCycles), "
              + "overloads \(status.overloads), latency \(String(describing: status.latency))")

        // Analysis per channel: Welch transfer estimate H = Σ R·S* / Σ |S|² after aligning R to S.
        let channelEQ = [eq.left, eq.right]
        for c in 0..<2 {
            let r = rec.recording[c].map(Double.init)
            let s = noise.map(Double.init)
            guard let lag = Spectral.bestLag(reference: s, signal: r, maxLag: Int(rate)) else {
                return XCTFail("ch\(c): no correlation between source and Wing recording (tap captured nothing?)")
            }
            let start = Int(0.5 * rate), len = Int(2 * rate)
            guard lag + start + len <= r.count else { return XCTFail("ch\(c): recording too short for lag \(lag)") }
            let x = Array(s[start..<(start + len)]), y = Array(r[(lag + start)..<(lag + start + len)])
            let freqs = DSPCheck.logFrequencies(from: 100, to: 16_000, perOctave: 3)
            let (binFreqs, measured) = Spectral.welchMagnitudeDB(x: x, y: y, sampleRate: rate, at: freqs)
            let analytic = FilterCascade.response(filters: channelEQ[c].filters, preampDB: channelEQ[c].preampDB,
                                                  frequencies: binFreqs, sampleRate: rate).magnitudeDB
            let err = zip(measured, analytic).map { abs($0 - $1) }.max() ?? .infinity
            print("[live] ch\(c): lag \(lag) frames, max |H − analytic| = \(err) dB (100 Hz–16 kHz, 1/3 oct)")
            XCTAssertLessThan(err, 0.5, "ch\(c) applied response")
        }
    }

    /// Always-on check of the live test's analysis: a synthetic "recording" (EQ'd source, delayed) must give the
    /// right lag and a transfer estimate within 0.05 dB, so a live failure means the audio path, not the maths.
    func testLiveAnalysisOnSyntheticRecording() throws {
        let eq = TestProfiles.speakers
        var rng = Noise(seed: 1234)
        let s = rng.block(144_000, amplitude: 0.1)
        let r = EQRenderer()
        try r.setEQ(StereoEQ(linked: eq), immediate: true)
        var e = [s]
        r.process(&e)
        let rec = [Double](repeating: 0, count: 777) + e[0].map(Double.init)
        let src = s.map(Double.init)
        let lag = try XCTUnwrap(Spectral.bestLag(reference: src, signal: rec, maxLag: 48_000))
        XCTAssertEqual(lag, 777)
        let x = Array(src[24_000..<120_000]), y = Array(rec[(lag + 24_000)..<(lag + 120_000)])
        let (bins, measured) = Spectral.welchMagnitudeDB(x: x, y: y, sampleRate: 48_000,
                                                          at: DSPCheck.logFrequencies(from: 100, to: 16_000, perOctave: 3))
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

enum Spectral {
    static func pow2(_ n: Int) -> Int { var p = 1; while p < n { p <<= 1 }; return p }

    /// Lag (0…maxLag) maximising the cross-correlation of `signal` against `reference`, via FFT.
    static func bestLag(reference: [Double], signal: [Double], maxLag: Int) -> Int? {
        let n = pow2(reference.count + signal.count)
        let a = FFT.forward(real: reference + [Double](repeating: 0, count: n - reference.count))
        let b = FFT.forward(real: signal + [Double](repeating: 0, count: n - signal.count))
        var re = [Double](repeating: 0, count: n), im = re
        for k in 0..<n {   // B · conj(A)
            re[k] = b.real[k] * a.real[k] + b.imag[k] * a.imag[k]
            im[k] = b.imag[k] * a.real[k] - b.real[k] * a.imag[k]
        }
        let xc = FFT.inverse(real: re, imag: im).real
        var best = 0, bestV = 0.0
        for l in 0...min(maxLag, n - 1) where abs(xc[l]) > bestV { bestV = abs(xc[l]); best = l }
        let energy = reference.reduce(0) { $0 + $1 * $1 }
        return bestV > 1e-3 * energy ? best : nil
    }

    /// |Σ Y·X* / Σ |X|²| (Hann, 50 % overlap, 8192-point) at the bins nearest `freqs`, in dB.
    static func welchMagnitudeDB(x: [Double], y: [Double], sampleRate: Double, at freqs: [Double]) -> (freqs: [Double], db: [Double]) {
        let m = 8192
        let win = (0..<m).map { 0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(m)) }
        var sxyR = [Double](repeating: 0, count: m / 2), sxyI = sxyR, sxx = sxyR
        var off = 0
        while off + m <= x.count {
            let fx = FFT.forward(real: (0..<m).map { x[off + $0] * win[$0] })
            let fy = FFT.forward(real: (0..<m).map { y[off + $0] * win[$0] })
            for k in 0..<(m / 2) {
                sxyR[k] += fy.real[k] * fx.real[k] + fy.imag[k] * fx.imag[k]
                sxyI[k] += fy.imag[k] * fx.real[k] - fy.real[k] * fx.imag[k]
                sxx[k] += fx.real[k] * fx.real[k] + fx.imag[k] * fx.imag[k]
            }
            off += m / 2
        }
        let bins = freqs.map { min(m / 2 - 1, max(1, Int(($0 / sampleRate * Double(m)).rounded()))) }
        return (bins.map { Double($0) * sampleRate / Double(m) },
                bins.map { k in 10 * log10((sxyR[k] * sxyR[k] + sxyI[k] * sxyI[k]) / (sxx[k] * sxx[k])) })
    }
}

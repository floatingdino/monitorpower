import MPCore
import MPEngine
import MPProfile
import XCTest

/// Offline: swaps / bypass toggles don't click, and the limiter is safe and transparent.
final class EQRendererTransitionTests: XCTestCase {
    let fs = 48_000.0

    private func tone(_ n: Int, offset: Int = 0) -> [Float] {
        (0..<n).map { i in
            let t = Double(i + offset) / 48_000
            return Float(0.2 * sin(2 * .pi * 1_000 * t) + 0.2 * sin(2 * .pi * 97 * t))
        }
    }

    static let profileA = StereoEQ(linked: EQSettings(preampDB: -6, filters: [
        PEQFilter(frequency: 1_000, gainDB: -9, q: 1),
        PEQFilter(frequency: 100, gainDB: -10, q: 4),
    ]))
    static let profileB = StereoEQ(linked: EQSettings(preampDB: -6, filters: [
        PEQFilter(frequency: 1_000, gainDB: 6, q: 1),
        PEQFilter(kind: .lowShelf, frequency: 120, gainDB: 8, q: 0.707),
        PEQFilter(kind: .highShelf, frequency: 6_000, gainDB: -6, q: 0.707),
    ]))

    /// Runs A for 0.5 s, triggers `change` and runs 0.5 s more. Returns (steady bound, transition max) of the
    /// second difference, plus the overall peak amplitude.
    private func runSwap(transition: Double, change: (EQRenderer) throws -> Void) throws
        -> (steady: Float, transition: Float, peak: Float, steadyPeak: Float) {
        var cfg = EQRenderer.Configuration(transitionSeconds: transition)
        cfg.limiter.enabled = false
        let r = EQRenderer(configuration: cfg, sampleRate: fs)
        try r.setEQ(Self.profileA, immediate: true)
        var first = [tone(24_000)]
        r.process(&first)
        try change(r)
        var second = [tone(24_000, offset: 24_000)]
        // Feed in 512-frame callbacks like the HAL does.
        var out: [Float] = []
        var i = 0
        while i < 24_000 {
            var chunk = [Array(second[0][i..<min(24_000, i + 512)])]
            r.process(&chunk)
            out += chunk[0]
            i += 512
        }
        second[0] = out
        let y = first[0] + second[0]
        let steadyA = DSPCheck.maxSecondDifference(y, 9_600..<24_000)
        let steadyB = DSPCheck.maxSecondDifference(y, 24_000 + 9_600..<48_000)
        let trans = DSPCheck.maxSecondDifference(y, 24_000..<24_000 + 9_600)
        let peakSteady = max(y[9_600..<24_000].map(abs).max()!, y[(24_000 + 9_600)...].map(abs).max()!)
        let peakTrans = y[24_000..<(24_000 + 9_600)].map(abs).max()!
        return (max(steadyA, steadyB), trans, peakTrans, peakSteady)
    }

    func testProfileSwapIsClickFree() throws {
        let smooth = try runSwap(transition: 0.02) { try $0.setEQ(Self.profileB) }
        // Instant switch with warm-started state (what `immediate: true` does) …
        let instant = try runSwap(transition: 0) { try $0.setEQ(Self.profileB) }
        // … and the naive approach: a fresh filter with cleared state (clicks).
        let hard = try runSwap(transition: 0) { try $0.setEQ(Self.profileB); $0.reset() }
        let ratio = smooth.transition / smooth.steady
        print("[swap] 2nd-diff steady \(smooth.steady), crossfade \(smooth.transition) (×\(ratio)), instant warm \(instant.transition / instant.steady)×, cold reset \(hard.transition) (×\(hard.transition / hard.steady)); peak \(smooth.peak) vs steady \(smooth.steadyPeak)")
        // Bound: during the 20 ms crossfade the waveform's curvature never exceeds 1.1× the steady-state maximum
        // (a click shows up as a spike far above it) and the amplitude never overshoots the louder program by >5%.
        XCTAssertLessThanOrEqual(smooth.transition, 1.1 * smooth.steady)
        XCTAssertLessThanOrEqual(smooth.peak, 1.05 * smooth.steadyPeak)
        XCTAssertGreaterThan(hard.transition, 1.1 * hard.steady, "metric must detect a cold filter restart")
    }

    func testBypassToggleIsClickFree() throws {
        let on = try runSwap(transition: 0.02) { $0.setBypass(true) }
        let hard = try runSwap(transition: 0) { $0.setBypass(true) }
        print("[bypass] 2nd-diff steady \(on.steady), ramp \(on.transition), hard \(hard.transition)")
        XCTAssertLessThanOrEqual(on.transition, 1.1 * on.steady)
        XCTAssertGreaterThan(hard.transition, 1.1 * hard.steady)
    }

    func testRapidSwapsStayBoundedAndSettle() throws {
        let r = EQRenderer(sampleRate: fs)
        var rng = Noise(seed: 5)
        var maxAbs: Float = 0
        for k in 0..<200 {
            try r.setEQ(k % 2 == 0 ? Self.profileA : Self.profileB)   // posts faster than a crossfade lasts
            var b = [rng.block(256, amplitude: 0.2)]
            r.process(&b)
            maxAbs = max(maxAbs, b[0].map(abs).max()!)
        }
        for _ in 0..<20 { var b = [rng.block(512, amplitude: 0.2)]; r.process(&b) }
        let st = r.statistics()
        XCTAssertFalse(st.programPending)
        XCTAssertFalse(st.crossfading)
        XCTAssertLessThan(maxAbs, 1)
        XCTAssertGreaterThan(st.programSwaps, 10)
    }

    // MARK: Limiter

    func testLimiterNeverExceedsThreshold() throws {
        let r = EQRenderer(sampleRate: fs)    // default limiter: −0.3 dBFS
        try r.setEQ(StereoEQ(linked: EQSettings(preampDB: 0, filters: [
            PEQFilter(frequency: 1_000, gainDB: 12, q: 1), PEQFilter(kind: .lowShelf, frequency: 100, gainDB: 10, q: 0.7)])),
            immediate: true)
        var rng = Noise(seed: 9)
        let threshold = Float(pow(10, -0.3 / 20))
        var peak: Float = 0
        for _ in 0..<100 {
            var b = [rng.block(512, amplitude: 1), (0..<512).map { _ in rng.next() * 0.99 }]
            r.process(&b)
            peak = max(peak, b[0].map(abs).max()!, b[1].map(abs).max()!)
        }
        // A full-scale 1 kHz tone boosted 12 dB.
        var sine = [(0..<48_000).map { Float(sin(2 * Double.pi * 1_000 * Double($0) / 48_000)) }]
        r.process(&sine)
        peak = max(peak, sine[0].map(abs).max()!)
        let st = r.statistics()
        print("[limiter] peak out \(peak) (threshold \(threshold)), limited frames \(st.limitedFrames), min gain \(st.minLimiterGainDB) dB")
        XCTAssertLessThanOrEqual(peak, threshold)
        XCTAssertLessThanOrEqual(peak, 1)
        XCTAssertGreaterThan(st.limitedFrames, 0)
    }

    func testLimiterIsBitTransparentBelowThreshold() throws {
        var off = EQRenderer.Configuration(); off.limiter.enabled = false
        let a = EQRenderer(sampleRate: fs), b = EQRenderer(configuration: off, sampleRate: fs)
        let eq = StereoEQ(linked: TestProfiles.tenBand)
        try a.setEQ(eq, immediate: true); try b.setEQ(eq, immediate: true)
        var rng = Noise(seed: 21)
        let x = rng.block(96_000, amplitude: 0.1)
        var ya = [x, x], yb = [x, x]
        a.process(&ya); b.process(&yb)
        XCTAssertLessThan(ya[0].map(abs).max()!, 0.95, "test signal must stay below the threshold")
        XCTAssertEqual(ya, yb)
        XCTAssertEqual(a.statistics().limitedFrames, 0)
        XCTAssertEqual(a.statistics().minLimiterGainDB, 0)
    }

    func testNonFiniteInputIsContained() throws {
        let r = EQRenderer(sampleRate: fs)
        try r.setEQ(StereoEQ(linked: TestProfiles.speakers), immediate: true)
        var bad: [[Float]] = [[0.1, .nan, 0.2, .infinity] + [Float](repeating: 0.1, count: 508)]
        r.process(&bad)
        XCTAssertTrue(bad[0].allSatisfy(\.isFinite))
        XCTAssertGreaterThan(r.statistics().nonFiniteResets, 0)
        var rng = Noise(seed: 1)
        var good = [rng.block(4_096, amplitude: 0.1)]
        r.process(&good)
        XCTAssertTrue(good[0].allSatisfy { $0.isFinite && abs($0) < 1 }, "recovers after the state reset")
    }
}

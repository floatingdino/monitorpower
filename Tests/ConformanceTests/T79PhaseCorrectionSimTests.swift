import Accelerate
import Foundation
import RTCore
import RTFit
import RTMeasure
import RTProfile
import RTSim
import XCTest

/// T79: opt-in phase correction end to end on the simulator. A speaker with a 100 Hz all-pass in its signal path
/// (what a ported box or a crossover leaves behind: excess phase that no magnitude EQ touches) is measured at five
/// positions of a room; the fitter must find the excess phase the positions share, the stored correction must
/// remove it when the same positions are measured again through it, and the magnitude must not move. The refusal
/// cases use the same measurements.
final class T79PhaseCorrectionSimTests: XCTestCase {
    static let fs = Harness.fs

    /// RBJ all-pass biquad coefficients (b0, b1, b2, a1, a2), normalised.
    static func allPass(_ f0: Double, q: Double = 0.7071) -> [Double] {
        let w = 2 * Double.pi * f0 / fs, alpha = sin(w) / (2 * q), a0 = 1 + alpha
        return [(1 - alpha) / a0, -2 * cos(w) / a0, 1, -2 * cos(w) / a0, (1 - alpha) / a0]
    }

    static func biquad(_ c: [Double], _ x: inout [Float]) {
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        for i in x.indices {
            let v = Double(x[i])
            let y = c[0] * v + c[1] * x1 + c[2] * x2 - c[3] * y1 - c[4] * y2
            x2 = x1; x1 = v; y2 = y1; y1 = y
            x[i] = Float(y)
        }
    }

    /// Causal FIR, same length (y[n] = Σ taps[j]·x[n−j]).
    static func fir(_ taps: [Float], _ x: inout [Float]) {
        let n = x.count, m = taps.count
        let padded = [Float](repeating: 0, count: m - 1) + x
        let reversed = [Float](taps.reversed())
        var y = [Float](repeating: 0, count: n)
        vDSP_conv(padded, 1, reversed, 1, &y, 1, vDSP_Length(n), vDSP_Length(m))
        x = y
    }

    struct Measured {
        var response: FrequencyResponse
        var usable: ClosedRange<Double>?
        var failed: Bool
        var position: PhasePosition { PhasePosition(response: response, usableRange: usable, failed: failed) }
    }

    /// One position measured through `allPassHz` (nil = the plain minimum-phase-ish speaker) and an optional
    /// correction FIR. The response is the analyser's, with phase, before any mic calibration.
    static func measure(_ system: SimulatedSystem, allPassHz: Double?, correction taps: [Float]? = nil) throws -> Measured {
        let rec = system.process(Harness.sweep.playback, sampleRate: fs) { x in
            if let taps { fir(taps, &x) }
            if let allPassHz { biquad(allPass(allPassHz), &x) }
        }
        let r = try MeasurementAnalyzer.analyze(recording: rec, sweep: Harness.sweep,
                                                config: Harness.analysisConfig(Harness.productWindow.irWindowing))
        return Measured(response: r.response, usable: r.quality.usableRange, failed: r.quality.verdict == .fail)
    }

    static let systems = SimScenario.bookshelfSmallRoom.positions(count: 5).map(\.system)
    static let withAllPass = Result { try systems.map { try measure($0, allPassHz: 100) } }
    static let plain = Result { try systems.map { try measure($0, allPassHz: nil) } }

    static func correction(from fit: PhaseFit) -> PhaseCorrection {
        func curve(_ c: PhaseChannelFit) -> PhaseCorrection.Curve { .init(frequencies: c.curve.frequencies, phaseDeg: c.curve.phaseDeg) }
        return PhaseCorrection(latencyMS: fit.latencyMS, left: curve(fit.left), right: fit.right.map(curve),
                               bandMinHz: fit.left.bandMin, bandMaxHz: fit.left.bandMax, positions: fit.left.positions)
    }

    /// The excess phase the positions share, as the fitter sees it: the positions' median phase change per step,
    /// summed from the top of `band` down (constant per-position offsets do not count). Returns the curve
    /// (frequency, degrees).
    static func sharedExcessCurve(_ m: [Measured], band: ClosedRange<Double>) -> [(Double, Double)] {
        let e = m.compactMap { PhaseFitter.excessPhase(of: $0.response, usableRange: $0.usable) }
        guard e.count == m.count, let f = e.first?.frequencies else { return [] }
        let idx = f.indices.filter { band.contains(f[$0]) }
        var out: [(Double, Double)] = [(f[idx[idx.count - 1]], 0)]
        var sum = 0.0
        for k in stride(from: idx.count - 2, through: 0, by: -1) {
            var d = e.map { $0.phaseDeg[idx[k]] - $0.phaseDeg[idx[k + 1]] }.map { $0 - ($0 / 360).rounded() * 360 }
            d.sort()
            sum += d[d.count / 2]
            out.append((f[idx[k]], sum))
        }
        return out.reversed()
    }

    static func sharedExcess(_ m: [Measured], band: ClosedRange<Double>) -> Double {
        sharedExcessCurve(m, band: band).map { abs($0.1) }.max() ?? .nan
    }

    // MARK: Correction

    func testFitRemovesTheSharedExcessPhaseAndLeavesMagnitudeAlone() throws {
        let before = try Self.withAllPass.get()
        let fit = try PhaseFitter.fit(positions: before.map(\.position))
        let pc = Self.correction(from: fit)
        XCTAssertTrue(pc.isActive)
        XCTAssertLessThanOrEqual(fit.latencyMS, 20)
        XCTAssertLessThanOrEqual(fit.rippleDB, 0.3)
        XCTAssertGreaterThan(fit.left.maxCorrectionDeg, 180, "a 2nd-order all-pass turns the phase a full cycle")

        // The profile round-trips the correction, and its taps are what the engine and the FIR export play.
        var profile = Profile(name: "Sim")
        profile.phaseCorrection = pc
        let stored = try ProfileJSON.decoder().decode(Profile.self, from: try ProfileJSON.encoder().encode(profile))
        let taps = try XCTUnwrap(stored.activePhaseCorrection).taps(for: .left, sampleRate: Self.fs)

        let after = try Self.systems.map { try Self.measure($0, allPassHz: 100, correction: taps) }
        // Judge between 30 Hz and the top of the fitted band: below 30 Hz the speaker is 20 dB down and the
        // minimum-phase estimate itself is uncertain.
        let band = max(30, fit.left.bandMin)...fit.left.bandMax
        let excessBefore = Self.sharedExcess(before, band: band), excessAfter = Self.sharedExcess(after, band: band)
        var worstMag = 0.0
        for (b, a) in zip(before, after) {
            for (i, hz) in b.response.frequencies.enumerated() where hz >= 30 && hz <= 18_000 {
                worstMag = max(worstMag, abs(a.response.magnitudeDB[i] - b.response.magnitudeDB[i]))
            }
        }
        print(String(format: "[t79-sim] fit: band %.0f–%.0f Hz, %d positions, coherence %.3f, max %.0f°, latency %.0f ms, ripple %.2f dB; "
                     + "shared excess phase %.0f° → %.0f°; worst magnitude change %.2f dB",
                     fit.left.bandMin, fit.left.bandMax, fit.left.positions, fit.left.meanCoherence, fit.left.maxCorrectionDeg,
                     fit.latencyMS, fit.rippleDB, excessBefore, excessAfter, worstMag))
        XCTAssertGreaterThan(excessBefore, 90)
        XCTAssertLessThan(excessAfter, 25)
        XCTAssertLessThan(worstMag, 0.5)
    }

    /// Without the all-pass the same speaker and room leave nothing worth 12 ms of latency: refused.
    func testMinimumPhaseSpeakerIsLeftAlone() throws {
        let m = try Self.plain.get()
        XCTAssertThrowsError(try PhaseFitter.fit(positions: m.map(\.position))) { e in
            print("[t79-sim] plain speaker: \(e)")
            XCTAssertTrue(e is PhaseFitRefusal)
        }
    }

    // MARK: Refusals

    func testRefusesSinglePosition() throws {
        let m = try Self.withAllPass.get()
        XCTAssertThrowsError(try PhaseFitter.fit(positions: [m[0].position])) {
            XCTAssertEqual($0 as? PhaseFitRefusal, .tooFewPositions(found: 1, needed: 3))
        }
    }

    /// A moving-mic or power-averaged response has no phase.
    func testRefusesMagnitudeOnlyData() throws {
        let m = try Self.withAllPass.get()
        let avg = m.map { PhasePosition(response: FrequencyResponse(frequencies: $0.response.frequencies, magnitudeDB: $0.response.magnitudeDB)) }
        XCTAssertThrowsError(try PhaseFitter.fit(positions: avg)) {
            guard case .noPhaseData = $0 as? PhaseFitRefusal else { return XCTFail("\($0)") }
        }
    }

    func testRefusesAFailedMeasurement() throws {
        var p = try Self.withAllPass.get().map(\.position)
        p[2].failed = true
        XCTAssertThrowsError(try PhaseFitter.fit(positions: p)) { XCTAssertEqual($0 as? PhaseFitRefusal, .measurementFailed) }
    }

    /// Positions whose excess phase differs (here: a different all-pass at each) are not a property of the
    /// speaker; nothing is corrected.
    func testRefusesWhenPositionsDisagree() throws {
        let tunings: [Double?] = [60, 140, 320, nil, 90]
        let m = try zip(Self.systems, tunings).map { try Self.measure($0.0, allPassHz: $0.1) }
        XCTAssertThrowsError(try PhaseFitter.fit(positions: m.map(\.position))) { e in
            print("[t79-sim] disagreeing positions: \(e)")
            XCTAssertTrue(e is PhaseFitRefusal)
        }
    }

    /// Stereo needs both sides: a right channel with one position refuses the pair.
    func testStereoRefusesWhenOneSideIsUnsupported() throws {
        let m = try Self.withAllPass.get().map(\.position)
        XCTAssertThrowsError(try PhaseFitter.fit(left: m, right: [m[0]])) {
            XCTAssertEqual($0 as? PhaseFitRefusal, .channel("Right", .tooFewPositions(found: 1, needed: 3)))
        }
    }
}

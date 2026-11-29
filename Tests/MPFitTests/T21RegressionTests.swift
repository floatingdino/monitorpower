import Foundation
import MPCore
import XCTest
@testable import MPFit

/// Regression tests for the T21 fixes (D1, D1b, D2, D4, duplicate filters, D3 support).
/// See docs/conformance.md for the end-to-end evidence.
final class T21RegressionTests: XCTestCase {
    func highPass(_ f: Double, order4: Bool = false) -> [PEQFilter] {
        let hp = PEQFilter(kind: .highPass, frequency: f, gainDB: 0, q: order4 ? 0.541 : 0.707)
        return order4 ? [hp, PEQFilter(kind: .highPass, frequency: f, gainDB: 0, q: 1.307)] : [hp]
    }

    /// Max realised filter gain (preamp excluded) from 10 Hz up to `f`.
    func maxGain(_ r: FitResult, upTo f: Double) -> Double {
        let g = FrequencyGrid.logSpaced(fmin: 10, fmax: f, pointsPerOctave: 96)
        return FilterCascade.response(filters: r.filters, frequencies: g, sampleRate: r.sampleRate).magnitudeDB.max()!
    }

    // MARK: D1 — never boost into the roll-off

    /// The old protection ended where the deficit vs the *target* dropped below threshold/2, so a
    /// room mode in the knee ended it early, and boost skirts from filters just above the region
    /// were never constrained (bookshelfSmallRoom got +4.7 dB at its corner).
    func testNoRealisedBoostAtOrBelowCornerDespiteModeInKnee() {
        let corner = 60.0   // 2nd-order Butterworth: −3 dB at 60 Hz, ≈ −7 dB at 45 Hz
        let meas = shaped(highPass(corner) + [
            pk(45, 8, 8),       // room mode inside the knee (lifts 45 Hz to ≈ +1 dB)
            pk(85, -4, 4),      // room dip just above the corner (tempts a boost whose skirt leaks)
            pk(140, 5, 6),
        ], base: flat(80))
        for target in [flat(), shaped([PEQFilter(kind: .lowShelf, frequency: 105, gainDB: 6, q: 0.7)])] {
            let r = PEQFitter.fit(measurement: meas, target: target, config: .room)
            let boost = maxGain(r, upTo: corner)
            print(String(format: "[T21] D1: max realised gain ≤ %.0f Hz %+.2f dB; protected below %.0f Hz; %@",
                         corner, boost, r.rolloffProtectedBelowHz ?? -1, r.filters.map { String(format: "%.0f/%+.1f/%.1f", $0.frequency, $0.gainDB, $0.q) }.description))
            XCTAssertLessThanOrEqual(boost, 0.5, "realised boost at/below the −3 dB corner")
            let prot = r.rolloffProtectedBelowHz
            XCTAssertNotNil(prot)
            // Detected from the measurement's trend: not ended by the 45 Hz mode (that would put
            // it below 45 Hz, as the T10 version's deficit rule did). The room dip at 85 Hz keeps
            // the measured response ≥ 3 dB down a little longer, which errs on the protected side.
            XCTAssertGreaterThanOrEqual(prot ?? 0, corner * 0.95)
            XCTAssertLessThan(prot ?? .infinity, corner * 2)
            XCTAssertTrue(r.warnings.contains { $0.contains("falls off below") })
            // The mode is never boosted (it may be cut).
            XCTAssertLessThanOrEqual(cascadeGain(r, at: 45), 0.5)
        }
    }

    /// Boosts placed just above the protected region may not leak into it (skirts count), and
    /// the protection is independent of the target level.
    func testBoostSkirtsAreConstrained() {
        let corner = 70.0
        let meas = shaped(highPass(corner, order4: true) + [pk(110, 1.5, 1.2)], base: flat(75))
        // A target with a strong bass shelf right above the corner.
        let target = shaped([PEQFilter(kind: .lowShelf, frequency: 150, gainDB: 8, q: 0.7)])
        let r = PEQFitter.fit(measurement: meas, target: target, config: .room)
        XCTAssertLessThanOrEqual(maxGain(r, upTo: corner), 0.5)
        XCTAssertGreaterThan(r.filters.filter { $0.gainDB > 0 }.count, 0, "the shelf above the knee is still realised")
        XCTAssertGreaterThan(cascadeGain(r, at: 120), 1.5)
        // Softer target: same protected region (detection never looks at the target).
        let r2 = PEQFitter.fit(measurement: meas, target: flat(), config: .room)
        XCTAssertEqual(r.rolloffProtectedBelowHz ?? -1, r2.rolloffProtectedBelowHz ?? -2, accuracy: 1e-9)
    }

    // MARK: D1b — the target's own shelf must not trigger protection

    func testFlatSpeakerGetsHarmanStyleShelf() {
        let meas = flat(80)  // flat to 10 Hz
        let target = shaped([PEQFilter(kind: .lowShelf, frequency: 105, gainDB: 5, q: 0.7)])
        let r = PEQFitter.fit(measurement: meas, target: target, config: .room)
        print("[T21] D1b: warnings \(r.warnings); gain @40 Hz \(String(format: "%+.2f", cascadeGain(r, at: 40)))")
        XCTAssertFalse(r.warnings.contains { $0.contains("falls off") }, "no bogus roll-off warning")
        XCTAssertNil(r.rolloffProtectedBelowHz)
        for f in [30.0, 40, 60] { XCTAssertGreaterThan(cascadeGain(r, at: f), 3.5, "shelf realised at \(f) Hz") }
        XCTAssertLessThanOrEqual(r.maxCascadeGainDB, FitConfig.room.maxTotalBoostDB! + 0.02, "within the boost cap")
    }

    /// Edge guard: when the measurement starts at the band edge nothing shows whether the speaker
    /// rolls off just below (an in-room sub can look flat there while it is −3 dB anechoically),
    /// so the `.room` preset does not boost the bottom 1/6 octave and ramps in above it.
    func testEdgeGuardWhenNothingIsMeasuredBelowTheBand() {
        let g = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 48)
        let meas = flat(80, grid: g)
        let target = shaped([PEQFilter(kind: .lowShelf, frequency: 60, gainDB: 6, q: 0.7)], base: flat(0, grid: g))
        let r = PEQFitter.fit(measurement: meas, target: target, config: .room)
        XCTAssertTrue(r.warnings.contains { $0.contains("no measurement below") })
        XCTAssertEqual(r.rolloffProtectedBelowHz ?? 0, 20 * pow(2, 1.0 / 6), accuracy: 0.01)
        XCTAssertLessThanOrEqual(maxGain(r, upTo: 22.4), 0.25)
        XCTAssertGreaterThan(cascadeGain(r, at: 40), 3, "the shelf is realised above the guard")
        // Data below the band edge lifts the guard (and then nothing is protected for a flat speaker).
        let r2 = PEQFitter.fit(measurement: flat(80), target: target, config: .room)
        XCTAssertNil(r2.rolloffProtectedBelowHz)
    }

    // MARK: D2 — preamp covers sweep transients too

    func testPreampCoversFullScaleSweep() {
        // High-Q boosts beside deep cuts ring (from the T10 headroom reproduction).
        let filters = [pk(28.2, 2.99, 9.37), pk(32.2, -15, 3.5), pk(48.5, -8.97, 7.61), pk(62, -10.23, 8.81),
                       pk(69.2, 3, 3.27), pk(96.7, -5.69, 10), pk(201.4, 1.64, 1.75), pk(306.1, -3, 1.5),
                       pk(5789.9, -1.55, 0.5), pk(17118.7, -3, 0.5)]
        let steady = PEQFitter.maxGain(filters: filters, sampleRate: fs).gainDB
        let sweep = PEQFitter.sweepPeak(filters: filters, sampleRate: fs)
        XCTAssertGreaterThan(sweep, steady + 0.5, "this set's transient need exceeds its steady-state need")
        let preamp = PEQFitter.preamp(for: filters, sampleRate: fs, marginDB: 0.5)
        XCTAssertEqual(preamp, -(sweep + 0.5), accuracy: 1e-9)
        // Independent check with the engine's DSP: a full-scale 2 s 10 Hz–20 kHz sweep stays ≤ −0.5 dBFS.
        let p = BiquadProcessor(channelCount: 1, filters: filters, preampDB: preamp, sampleRate: fs)
        let T = 2.0, f1 = 10.0, f2 = 20_000.0
        let L = (f1 * T / log(f2 / f1)).rounded() / f1
        let n = Int(L * log(f2 / f1) * fs)
        var x = (0..<n).map { Float(sin(2 * Double.pi * f1 * L * (exp(Double($0) / (fs * L)) - 1))) }
        for i in 0..<2400 { x[i] *= Float(0.5 - 0.5 * cos(Double.pi * Double(i) / 2400)) }
        x += [Float](repeating: 0, count: Int(0.3 * fs))
        var ch = [x]
        p.process(&ch)
        let peak = 20 * log10(Double(ch[0].map { abs($0) }.max()!))
        print(String(format: "[T21] D2: steady %.2f dB, sweep %.2f dBFS, preamp %.2f dB, processed sweep peak %.2f dBFS", steady, sweep, preamp, peak))
        XCTAssertLessThanOrEqual(peak, -0.5 + 0.01)
        // Through the fitter: both figures are exposed and the preamp is the larger requirement.
        let r = PEQFitter.fit(measurement: shaped([pk(40, 8, 8), pk(50, -6, 6), pk(70, 7, 9)], base: flat(70)),
                              target: flat(), config: exactConfig)
        XCTAssertNotNil(r.sweepPeakDB)
        XCTAssertLessThanOrEqual(r.preampDB, r.steadyStatePreampDB! + 1e-12)
        XCTAssertEqual(r.preampDB, -(max(r.maxCascadeGainDB, r.sweepPeakDB!) + exactConfig.preampMarginDB), accuracy: 1e-9)
    }

    // MARK: D4 — prediction = smooth(measurement + correction)

    func testPredictionIsSmoothedAfterAddingTheCorrection() {
        let meas = shaped([pk(32, 12, 12), pk(45, -5, 3), pk(120, 6, 8)], base: flat(70))
        let r = PEQFitter.fit(measurement: meas, target: flat(), config: .room)
        let corr = FilterCascade.response(filters: r.filters, frequencies: meas.frequencies, sampleRate: fs)
        let expected = FrequencyResponse(frequencies: meas.frequencies,
                                         magnitudeDB: zip(meas.magnitudeDB, corr.magnitudeDB).map { $0 + $1 })
            .smoothed(.fractionalOctave(12)).resampled(to: r.predicted.frequencies)!
        let old = FrequencyResponse(frequencies: r.predicted.frequencies,
                                    magnitudeDB: zip(r.smoothedMeasurement.magnitudeDB, r.correction.magnitudeDB).map { $0 + $1 - r.preampDB })
        let dNew = r.predicted.deviation(from: expected, in: 20...20_000)!
        let dOld = old.deviation(from: expected, in: 20...300)!
        print(String(format: "[T21] D4: predicted vs smooth(meas+corr) max %.4f dB; old formula differs by %.2f dB", dNew.maxAbs, dOld.maxAbs))
        XCTAssertLessThan(dNew.maxAbs, 1e-6)
        XCTAssertGreaterThan(dOld.maxAbs, 0.3, "the fixture distinguishes the two orders")
        // `after` is computed from the new prediction.
        XCTAssertEqual(r.after, ErrorStats.compute(response: r.predicted, target: r.alignedTarget, band: r.band))
    }

    // MARK: Duplicate filters at the transition limits

    /// Reproduces the real-recording symptom (three near-identical −3 dB Q 0.5 cuts at
    /// 14.1–14.3 kHz): before T21 this fixture gave −3 dB Q 0.5 at 14 028 Hz and 14 223 Hz.
    func testNoStackedNearDuplicatesAboveTransition() {
        let meas = shaped([PEQFilter(kind: .highShelf, frequency: 8000, gainDB: 9, q: 0.7), pk(80, 6, 4)], base: flat(70))
        let r = PEQFitter.fit(measurement: meas, target: flat(), config: .room)
        let tr = FitConfig.room.transition!
        let above = r.filters.filter { $0.frequency > tr.frequency }
        print("[T21] dup: \(r.filters.map { String(format: "%.0f/%+.2f/%.2f", $0.frequency, $0.gainDB, $0.q) })")
        for (i, a) in above.enumerated() {
            XCTAssertGreaterThanOrEqual(a.gainDB, -tr.maxCutDB - 1e-9, "transition cap holds")
            for b in above[(i + 1)...] where a.kind == b.kind {
                let df = abs(log2(a.frequency / b.frequency))
                let qr = max(a.q, b.q) / min(a.q, b.q)
                let bw = 2 / log(2.0) * asinh(1 / (2 * min(a.q, b.q)))
                XCTAssertFalse(df < max(1.0 / 6, bw / 4) && qr < 1.5,
                               String(format: "near-duplicates %.0f Hz / %.0f Hz", a.frequency, b.frequency))
            }
        }
        XCTAssertTrue(r.filters.contains { $0.frequency < tr.frequency && $0.gainDB < -4 }, "the 80 Hz mode is still cut")
    }

    /// Merging works directly on a stacked set and keeps the merged filter within the cap.
    func testMergeCombinesPinnedStack() {
        let g = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 24)
        let engine = FitEngine(grid: FastGrid(g, sampleRate: fs), desired: [Double](repeating: 0, count: g.count),
                               weights: [Double](repeating: 1, count: g.count), config: .room)
        func b(_ f: Double, _ gain: Double, _ q: Double) -> BandParams {
            BandParams(kind: .peaking, logF: log(f), gain: gain, logQ: log(q))
        }
        var bands = [b(80, -6, 4), b(14_100, -3, 0.5), b(14_200, -3, 0.5), b(14_300, -3, 0.5)]
        XCTAssertTrue(engine.mergeDuplicates(&bands))
        XCTAssertEqual(bands.count, 2)
        let hf = bands.first { exp($0.logF) > 1000 }!
        XCTAssertEqual(hf.gain, -3, accuracy: 1e-9, "merged result respects the transition cut cap")
        XCTAssertEqual(exp(hf.logF), 14_200, accuracy: 50)
        // Below the transition a stack that exceeds one filter's limit stays (e.g. a +6 dB shelf
        // from two +3 dB filters, governed by the total-boost limit), a stack that fits is merged.
        var low = [b(50, 3, 0.7), b(52, 3, 0.7)]
        XCTAssertFalse(engine.mergeDuplicates(&low))
        var fits = [b(50, 1, 0.7), b(52, 1.5, 0.7)]
        XCTAssertTrue(engine.mergeDuplicates(&fits))
        XCTAssertEqual(fits.first!.gain, 2.5, accuracy: 1e-9)
    }

    // MARK: D3 support

    func testRestrictedToUsableRange() {
        let c = FitConfig.room.restricted(to: 69...22_000)
        XCTAssertEqual(c.fmin, 69); XCTAssertEqual(c.fmax, 20_000)
        var expected = FitConfig.room
        expected.fmin = 69
        XCTAssertEqual(c, expected, "only the band changes")
        let none = FitConfig.room.restricted(to: 30_000...40_000)
        XCTAssertEqual(none.fmin, none.fmax)
        let r = PEQFitter.fit(measurement: shaped([pk(50, 8, 4), pk(500, 4, 2)], base: flat(70)), target: flat(), config: c)
        XCTAssertEqual(r.bandMin, 69)
        XCTAssertTrue(r.filters.allSatisfy { $0.frequency >= 69 - 1e-6 })
        let empty = PEQFitter.fit(measurement: flat(70), target: flat(), config: none)
        XCTAssertTrue(empty.filters.isEmpty)
        XCTAssertFalse(empty.warnings.isEmpty)
    }

    // MARK: Codable compatibility

    func testDecodesOlderJSON() throws {
        let rp = try JSONDecoder().decode(RolloffProtection.self, from: Data(#"{"thresholdDB":6}"#.utf8))
        XCTAssertEqual(rp.thresholdDB, 6)
        XCTAssertEqual(rp.marginOctaves, RolloffProtection().marginOctaves)
        XCTAssertEqual(rp.rampDBPerOctave, RolloffProtection().rampDBPerOctave)
        var noRamp = RolloffProtection(); noRamp.rampDBPerOctave = nil
        XCTAssertEqual(try JSONDecoder().decode(RolloffProtection.self, from: JSONEncoder().encode(noRamp)), noRamp)
        // A FitResult encoded before the new optional fields existed still decodes.
        let r = PEQFitter.fit(measurement: shaped([pk(500, 4, 2)]), target: flat(), config: exactConfig)
        var obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(r)) as! [String: Any]
        for k in ["sweepPeakDB", "rolloffProtectedBelowHz", "rolloffProtectedAboveHz", "steadyStatePreampDB"] { obj[k] = nil }
        let back = try JSONDecoder().decode(FitResult.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertNil(back.sweepPeakDB)
        XCTAssertEqual(back.filters, r.filters)
    }
}

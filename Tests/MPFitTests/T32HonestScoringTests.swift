import Foundation
import MPCore
import XCTest
@testable import MPFit

/// T32: structured regions left alone, correctable-band error, plain change summary.
final class T32HonestScoringTests: XCTestCase {
    func highPass(_ f: Double) -> PEQFilter { PEQFilter(kind: .highPass, frequency: f, gainDB: 0, q: 0.707) }

    /// Speaker rolling off at 50 Hz (2nd order), a bass mode at 70 Hz, a narrow deep null at 120 Hz.
    var roomSpeaker: FrequencyResponse { shaped([highPass(50), pk(70, 6, 5), pk(120, -20, 8)], base: flat(80)) }

    // MARK: Region extraction

    func testRolloffAndNullRegionsAreReported() {
        let r = PEQFitter.fit(measurement: roomSpeaker, target: flat(), config: .room)
        let regions = r.leftAloneRegions
        let roll = regions.first { $0.reason == .rolloffLow }
        XCTAssertNotNil(roll, "\(regions)")
        XCTAssertEqual(roll?.lowHz ?? 0, r.bandMin, accuracy: 1e-9)
        XCTAssertEqual(roll?.highHz ?? 0, r.rolloffProtectedBelowHz ?? -1, accuracy: 1e-9, "same region as the warning")
        XCTAssertEqual(roll?.frequencyHz ?? 0, 50, accuracy: 8, "−3 dB corner")
        XCTAssertTrue(roll?.explanation.contains("roll-off") ?? false)
        let null = regions.first { $0.reason == .null }
        XCTAssertNotNil(null, "\(regions)")
        XCTAssertEqual(null?.frequencyHz ?? 0, 120, accuracy: 6)
        XCTAssertTrue((null?.lowHz ?? .infinity) < 120 && (null?.highHz ?? 0) > 120)
        XCTAssertLessThan(null?.depthDB ?? 0, -6)
        XCTAssertTrue(null?.explanation.contains("room null") ?? false)
        XCTAssertEqual(null?.shortReason, "room null — try moving the speaker")
        // Every protection warning has a structured counterpart.
        XCTAssertTrue(r.warnings.contains { $0.contains("falls off below") })
        XCTAssertTrue(r.warnings.contains { $0.contains("narrow dip") })
        // Sorted, inside the audible span, and the standalone detector agrees exactly.
        XCTAssertEqual(regions.map(\.lowHz), regions.map(\.lowHz).sorted())
        // (T51: boost-limited spans need the fit and only appear on the fit's regions.)
        XCTAssertEqual(PEQFitter.regions(measurement: roomSpeaker, config: .room), regions.filter { $0.reason != .boostLimited })
    }

    func testCleanResponseHasNoProtectionRegions() {
        let meas = shaped([pk(200, 5, 2), pk(3000, -4, 2)], base: flat(80))   // flat to 10 Hz, no nulls
        let r = PEQFitter.fit(measurement: meas, target: flat(), config: .room)
        XCTAssertEqual(r.leftAloneRegions.filter { !$0.isOutsideBand }, [], "\(r.leftAloneRegions)")
        // Band 20 Hz–20 kHz (fmax) → nothing outside the audible span either.
        XCTAssertEqual(r.leftAloneRegions, [])
        XCTAssertEqual(r.correctableSegments, [r.band])
        // No region → correctable statistics equal the full-band ones.
        XCTAssertEqual(r.correctableBefore, r.before)
        XCTAssertEqual(r.correctableAfter, r.after)
    }

    func testOutsideBandAndTransitionRegions() {
        var cfg = FitConfig.room
        cfg = cfg.restricted(to: 35...12_000)
        cfg.transition = .none(above: 300)
        let r = PEQFitter.fit(measurement: flat(80), target: flat(), config: cfg)
        let reasons = Set(r.leftAloneRegions.map(\.reason))
        XCTAssertTrue(reasons.isSuperset(of: [.outsideBandLow, .outsideBandHigh, .aboveTransition]), "\(r.leftAloneRegions)")
        let low = r.leftAloneRegions.first { $0.reason == .outsideBandLow }!
        XCTAssertEqual(low.range, 20...35)
        XCTAssertEqual(r.leftAloneRegions.first { $0.reason == .aboveTransition }!.lowHz, 300, accuracy: 1e-9)
        XCTAssertEqual(r.correctableSegments.last?.upperBound ?? 0, 300, accuracy: 1e-9)
    }

    func testRegionsAreCodable() throws {
        let r = PEQFitter.fit(measurement: roomSpeaker, target: flat(), config: .room)
        let data = try JSONEncoder().encode(r)
        let back = try JSONDecoder().decode(FitResult.self, from: data)
        XCTAssertEqual(back, r)
        let json = String(decoding: try JSONEncoder().encode(r.leftAloneRegions), as: UTF8.self)
        XCTAssertTrue(json.contains("\"reason\":\"rolloff-low\""), json)
        XCTAssertTrue(json.contains("\"reason\":\"null\""), json)
        XCTAssertTrue(json.contains("\"explanation\""), json)
    }

    func testOlderResultsWithoutRegionsStillDecode() throws {
        let r = PEQFitter.fit(measurement: flat(80), target: flat(), config: .room)
        var obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(r)) as! [String: Any]
        for k in ["regions", "correctableBefore", "correctableAfter", "summary"] { obj.removeValue(forKey: k) }
        let old = try JSONDecoder().decode(FitResult.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertNil(old.regions)
        XCTAssertEqual(old.leftAloneRegions, [])
        XCTAssertEqual(old.correctableAfterStats, old.after)
    }

    // MARK: Correctable-band error

    func testCorrectableErrorExcludesRegions() {
        let r = PEQFitter.fit(measurement: roomSpeaker, target: flat(), config: .room)
        // The unreachable bass roll-off and the null dominate the full-band figure, not the correctable one.
        XCTAssertLessThan(r.correctableAfterStats.rmsDB, r.after.rmsDB, "\(r.correctableAfterStats.rmsDB) vs \(r.after.rmsDB)")
        XCTAssertLessThan(r.correctableAfterStats.maxAbsDB, r.after.maxAbsDB)
        // The largest correctable deviation is outside every region.
        let f = r.correctableAfterStats.maxAbsFrequency
        XCTAssertFalse(r.leftAloneRegions.contains { $0.lowHz < f && f < $0.highHz }, "max at \(f) Hz")
        // The octaves at the very bottom (inside the roll-off region) are not scored at all.
        let full = Set(r.after.octaveBands.map(\.centerFrequency))
        let corr = Set(r.correctableAfterStats.octaveBands.map(\.centerFrequency))
        XCTAssertTrue(corr.isSubset(of: full))
        XCTAssertFalse(corr.contains(1000 / 64), "15.6 Hz octave is left alone")
        XCTAssertFalse(corr.contains(1000 / 32), "31 Hz octave is left alone")
        XCTAssertTrue(corr.contains(1000))
    }

    func testCorrectableStatsHelperOnSyntheticCurves() {
        // Response = target except for a 10 dB step inside 100–200 Hz.
        let g = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 48)
        let target = FrequencyResponse(frequencies: g, magnitudeDB: g.map { _ in 0 })
        let resp = FrequencyResponse(frequencies: g, magnitudeDB: g.map { $0 > 100 && $0 < 200 ? 10 : 0 })
        let region = FitRegion(reason: .null, lowHz: 95, highHz: 210, frequencyHz: 140, depthDB: -10)
        let full = ErrorStats.compute(response: resp, target: target, band: 20...20_000)
        let corr = ErrorStats.compute(response: resp, target: target, band: 20...20_000, excluding: [region])
        XCTAssertGreaterThan(full.maxAbsDB, 9)
        XCTAssertLessThan(corr.maxAbsDB, 1e-9)
        XCTAssertLessThan(corr.rmsDB, 1e-9)
        XCTAssertEqual(FitRegion.correctableSegments(of: 20...20_000, excluding: [region]), [20...95, 210...20_000])
        XCTAssertEqual(FitRegion.correctableFraction(of: 95...210, excluding: [region]), 0, accuracy: 1e-12)
        XCTAssertEqual(FitRegion.dominant(in: 88...177, among: [region]), region)
        // No overlap → identical to the plain computation.
        XCTAssertEqual(ErrorStats.compute(response: resp, target: target, band: 300...3000, excluding: [region]),
                       ErrorStats.compute(response: resp, target: target, band: 300...3000))
    }

    // MARK: Change summary

    func testSummaryNamesTheTamedPeakAndTheNull() {
        let r = PEQFitter.fit(measurement: roomSpeaker, target: flat(), config: .room)
        let s = ChangeSummary.make(for: r)
        XCTAssertEqual(r.summary, s, "the fit stores the same summary")
        let peak = s.items.first { $0.kind == .peakReduced }
        XCTAssertNotNil(peak, s.text)
        XCTAssertEqual(peak?.frequencyHz ?? 0, 70, accuracy: 10, s.text)
        XCTAssertLessThan(peak?.changeDB ?? 0, -2)
        XCTAssertTrue(s.text.hasPrefix("Bass peak at "), s.text)
        XCTAssertTrue(s.text.contains("tamed by"), s.text)
        XCTAssertTrue(s.text.contains("left alone (room null — try moving the speaker)"), s.text)
        XCTAssertTrue(s.text.contains("bass below"), s.text)
        XCTAssertTrue(s.text.hasSuffix("."))
        print("[T32] summary: \(s.text)")
    }

    func testSummaryPhrasesExactly() {
        // A hand-built result: one −4 dB change at 50 Hz, a null at 120 Hz.
        let g = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 48)
        let flat0 = FrequencyResponse(frequencies: g, magnitudeDB: g.map { _ in 0 })
        let before = FrequencyResponse(frequencies: g, magnitudeDB: g.map { max(0, 4 - 10 * abs(log2($0 / 50))) })
        var r = PEQFitter.fit(measurement: flat0, target: flat0, config: FitConfig())
        r.filters = [pk(50, -4, 4)]
        r.smoothedMeasurement = before
        r.predicted = flat0
        r.regions = [FitRegion(reason: .null, lowHz: 110, highHz: 130, frequencyHz: 120, depthDB: -12)]
        let s = ChangeSummary.make(for: r)
        XCTAssertEqual(s.text, "Bass peak at 50 Hz tamed by 4 dB; dip at 120 Hz left alone (room null — try moving the speaker).")
        XCTAssertEqual(s.items.map(\.kind), [.peakReduced, .leftAlone])
    }

    func testSummaryWhenNothingChanges() {
        let r = PEQFitter.fit(measurement: flat(80), target: flat(), config: .room)
        let s = ChangeSummary.make(for: r)
        XCTAssertEqual(s.items.first?.kind, .unchanged)
        XCTAssertEqual(s.text, "No correction needed in the correctable band.")
    }

    func testHzFormatting() {
        XCTAssertEqual(FitRegion.hz(50), "50 Hz")
        XCTAssertEqual(FitRegion.hz(1200), "1.2 kHz")
        XCTAssertEqual(FitRegion.hz(2000), "2 kHz")
        XCTAssertEqual(FitRegion.hz(16_000), "16 kHz")
    }
}

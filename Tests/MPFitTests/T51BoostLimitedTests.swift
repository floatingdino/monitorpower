import Foundation
import MPCore
import XCTest
@testable import MPFit

/// T51: spans a boost limit left below the target are reported as `.boostLimited` regions, left out of the
/// correctable-band score; a poor fit with boost to spare and residual peaks are not.
final class T51BoostLimitedTests: XCTestCase {
    /// Generic peaking-only fit with a +3 dB boost limit (per filter and in total, so it cannot stack two boosts) and
    /// no protections.
    var limited3: FitConfig { FitConfig(maxBoostDB: 3, maxTotalBoostDB: 3) }

    /// A broad 6 dB dip at 100 Hz (Q 1, ≈ 1.4 octaves: far too wide for a null).
    var broadDip: FrequencyResponse { shaped([pk(100, -6, 1)], base: flat(80)) }

    func limitedRegions(_ r: FitResult) -> [FitRegion] { r.leftAloneRegions.filter { $0.reason == .boostLimited } }

    // MARK: The two documented shapes

    func testBroadDipBeyondTheBoostLimitIsLeftShort() {
        let r = PEQFitter.fit(measurement: broadDip, target: flat(), config: limited3)
        let regions = limitedRegions(r)
        XCTAssertEqual(regions.count, 1, "\(r.leftAloneRegions)")
        guard let region = regions.first else { return }
        XCTAssertTrue(region.range.contains(100), "\(region)")
        XCTAssertEqual(region.boostLimit, .perFilter)
        XCTAssertEqual(region.boostLimitDB ?? 0, 3, accuracy: 1e-9)
        XCTAssertGreaterThan(region.shortfallDB ?? 0, PEQFitter.boostLimitedThresholdDB)
        XCTAssertEqual(region.appliedBoostDB ?? 0, 3, accuracy: 0.6)
        XCTAssertTrue(region.isPartlyLifted)
        XCTAssertEqual(region.label, "dip at \(FitRegion.hz(region.frequencyHz!))")
        XCTAssertEqual(region.shortReason, "more boost than the +3 dB limit allows — raise the Boost setting to fill it")
        XCTAssertTrue(region.explanation.contains("+3 dB per-filter limit"), region.explanation)
        XCTAssertTrue(region.explanation.contains("not counted as a fail"), region.explanation)
        XCTAssertEqual(region.verdictPhrase, "left short by design")
        // Not known without the fit.
        XCTAssertEqual(PEQFitter.regions(measurement: broadDip, config: limited3).filter { $0.reason == .boostLimited }, [])
        // The summary says it was lifted, but not all the way.
        let s = r.summary?.text ?? ""
        XCTAssertTrue(s.contains("lifted by 3 dB but left"), s)
        XCTAssertTrue(s.contains("short (more boost than the +3 dB limit allows"), s)
        XCTAssertFalse(s.contains("left alone"), s)
        print("[T51] broad dip: \(region.explanation) | \(s)")
    }

    func testBassShelfAboveTheRolloffIsLeftShortByTheRamp() throws {
        // Speaker rolling off at 50 Hz; the target asks for a +6 dB bass shelf below ~100 Hz.
        let speaker = shaped([PEQFilter(kind: .highPass, frequency: 50, gainDB: 0, q: 0.707)], base: flat(80))
        let target = shaped([PEQFilter(kind: .lowShelf, frequency: 100, gainDB: 6, q: 0.7)])
        let r = PEQFitter.fit(measurement: speaker, target: target, config: .room)
        let roll = try XCTUnwrap(r.leftAloneRegions.first { $0.reason == .rolloffLow }, "\(r.leftAloneRegions)")
        let ramp = try XCTUnwrap(limitedRegions(r).first, "\(r.leftAloneRegions)")
        // Right above the roll-off region, touching it, not overlapping it; the roll-off region itself is unchanged.
        XCTAssertEqual(ramp.lowHz, roll.highHz, accuracy: 1e-9)
        XCTAssertEqual(roll.highHz, r.rolloffProtectedBelowHz ?? -1, accuracy: 1e-9)
        XCTAssertEqual(ramp.boostLimit, .rolloffRamp)
        XCTAssertTrue(ramp.label.hasPrefix("bass below "), ramp.label)
        XCTAssertEqual(ramp.shortReason, "boost only fades in just above the speaker's roll-off")
        // Regions stay sorted and disjoint.
        let inBand = r.leftAloneRegions.filter { !$0.isOutsideBand }
        for (a, b) in zip(inBand, inBand.dropFirst()) { XCTAssertLessThanOrEqual(a.highHz, b.lowHz + 1e-9, "\(a) / \(b)") }
        // The detector without a fit (used for the tone-trim protection edge) is unchanged.
        XCTAssertEqual(PEQFitter.regions(measurement: speaker, config: .room), r.leftAloneRegions.filter { $0.reason != .boostLimited })
        print("[T51] ramp: \(ramp.lowHz)–\(ramp.highHz) Hz, \(ramp.explanation) | \(r.summary?.text ?? "")")
    }

    // MARK: Not marked

    func testDipWithinTheLimitsIsNotMarked() {
        let meas = shaped([pk(100, -2.5, 1)], base: flat(80))
        let r = PEQFitter.fit(measurement: meas, target: flat(), config: limited3)
        XCTAssertEqual(limitedRegions(r), [], "\(r.leftAloneRegions)")
        XCTAssertLessThan(r.correctableAfterStats.maxAbsDB, 1)
    }

    func testPoorFitWithBoostToSpareStaysAssessable() {
        // The same 6 dB dip, "corrected" by nothing at all: the limit was never touched, so nothing is excused.
        let fit = PEQFitter.fit(measurement: broadDip, target: flat(), config: limited3)
        let none = PEQFitter.boostLimitedRegions(measurement: broadDip, alignedTarget: fit.alignedTarget,
                                                 predicted: fit.smoothedMeasurement, filters: [], config: limited3)
        XCTAssertEqual(none, [])
        // A lazy +1 dB boost (2 dB of allowance unused, a third of the 5 dB shortfall) is not excused either.
        let lazy = [pk(100, 1, 1)]
        let corr = FilterCascade.response(filters: lazy, frequencies: fit.smoothedMeasurement.frequencies, sampleRate: fs)
        let predicted = FrequencyResponse(frequencies: corr.frequencies,
                                          magnitudeDB: zip(fit.smoothedMeasurement.magnitudeDB, corr.magnitudeDB).map(+))
        XCTAssertEqual(PEQFitter.boostLimitedRegions(measurement: broadDip, alignedTarget: fit.alignedTarget,
                                                     predicted: predicted, filters: lazy, config: limited3), [])
        // The fit's own +3 dB boost (pinned at the limit) is.
        XCTAssertFalse(PEQFitter.boostLimitedRegions(measurement: broadDip, alignedTarget: fit.alignedTarget,
                                                     predicted: fit.predicted, filters: fit.filters, config: limited3).isEmpty)
    }

    func testResidualPeakIsNotMarked() {
        // A 10 dB peak the −3 dB cut limit cannot remove: a cut limit, not a boost limit.
        var cfg = limited3
        cfg.maxCutDB = 3
        cfg.maxFilters = 1
        let meas = shaped([pk(100, 10, 1)], base: flat(80))
        let r = PEQFitter.fit(measurement: meas, target: flat(), config: cfg)
        XCTAssertGreaterThan(r.correctableAfterStats.maxAbsDB, 3, "the peak remains and is still scored")
        XCTAssertEqual(limitedRegions(r), [], "\(r.leftAloneRegions)")
        // Pure function on the uncorrected peak (with a pinned boost elsewhere would not matter either).
        let none = PEQFitter.boostLimitedRegions(measurement: meas, alignedTarget: r.alignedTarget,
                                                 predicted: r.smoothedMeasurement, filters: [], config: cfg)
        XCTAssertEqual(none, [])
    }

    func testRaisingTheBoostLimitRemovesTheRegion() {
        var cfg = limited3
        cfg.maxBoostDB = 9
        cfg.maxTotalBoostDB = 9
        let r = PEQFitter.fit(measurement: broadDip, target: flat(), config: cfg)
        XCTAssertEqual(limitedRegions(r), [], "\(r.leftAloneRegions)")
        XCTAssertLessThan(r.correctableAfterStats.maxAbsDB, 1.5)
    }

    // MARK: Scoring

    func testCorrectableStatsExcludeTheRegion() throws {
        let r = PEQFitter.fit(measurement: broadDip, target: flat(), config: limited3)
        let region = try XCTUnwrap(limitedRegions(r).first)
        let others = r.leftAloneRegions.filter { $0.reason != .boostLimited }
        let withIt = ErrorStats.compute(response: r.predicted, target: r.alignedTarget, band: r.band, excluding: others)
        XCTAssertEqual(r.correctableAfterStats, ErrorStats.compute(response: r.predicted, target: r.alignedTarget,
                                                                   band: r.band, excluding: r.leftAloneRegions))
        XCTAssertGreaterThan(withIt.maxAbsDB, 2, "scored, the dip's remainder would count")
        XCTAssertLessThan(r.correctableAfterStats.maxAbsDB, PEQFitter.boostLimitedThresholdDB + 0.3)
        let f = r.correctableAfterStats.maxAbsFrequency
        XCTAssertFalse(f > region.lowHz * 1.001 && f < region.highHz * 0.999, "max at \(f) Hz, inside \(region.range)")
        XCTAssertFalse(r.correctableSegments.contains { $0.lowerBound < region.highHz * 0.999 && $0.upperBound > region.lowHz * 1.001 })
    }

    func testThresholdAndExhaustionOnSyntheticCurves() {
        // A hand-made correction: target 0 dB, response short by 2 dB over 80–125 Hz, one +3 dB filter at 100 Hz
        // (pinned at the +3 dB limit). Generic config, so no protections interfere.
        let g = FrequencyGrid.logSpaced(fmin: 10, fmax: 24_000, pointsPerOctave: 96)
        let target = FrequencyResponse(frequencies: g, magnitudeDB: g.map { _ in 0 })
        let short = FrequencyResponse(frequencies: g, magnitudeDB: g.map { $0 > 80 && $0 < 125 ? -2 : 0 })
        let measurement = FrequencyResponse(frequencies: g, magnitudeDB: g.map { _ in 80 })
        let pinned = [pk(100, 3, 2)]
        let regions = PEQFitter.boostLimitedRegions(measurement: measurement, alignedTarget: target, predicted: short,
                                                    filters: pinned, config: limited3)
        XCTAssertEqual(regions.count, 1, "\(regions)")
        XCTAssertEqual(regions.first?.lowHz ?? 0, 80, accuracy: 2)
        XCTAssertEqual(regions.first?.highHz ?? 0, 125, accuracy: 3)
        XCTAssertEqual(regions.first?.shortfallDB ?? 0, 2, accuracy: 1e-9)
        // Under the 1 dB threshold: nothing.
        let barely = FrequencyResponse(frequencies: g, magnitudeDB: g.map { $0 > 80 && $0 < 125 ? -0.9 : 0 })
        XCTAssertEqual(PEQFitter.boostLimitedRegions(measurement: measurement, alignedTarget: target, predicted: barely,
                                                     filters: pinned, config: limited3), [])
        // The same filter well under a +6 dB limit: boost to spare, nothing.
        var roomy = limited3
        roomy.maxBoostDB = 6
        roomy.maxTotalBoostDB = nil
        XCTAssertEqual(PEQFitter.boostLimitedRegions(measurement: measurement, alignedTarget: target, predicted: short,
                                                     filters: pinned, config: roomy), [])
    }

    // MARK: Codable

    func testBoostLimitedRegionsAreCodableAndUnknownReasonsAreSkipped() throws {
        let r = PEQFitter.fit(measurement: broadDip, target: flat(), config: limited3)
        let data = try JSONEncoder().encode(r)
        XCTAssertEqual(try JSONDecoder().decode(FitResult.self, from: data), r)
        let json = String(decoding: try JSONEncoder().encode(r.leftAloneRegions), as: UTF8.self)
        XCTAssertTrue(json.contains("\"reason\":\"boost-limited\""), json)
        XCTAssertTrue(json.contains("\"boostLimit\":\"max-boost\""), json)
        // Other regions carry no new keys.
        let roll = String(decoding: try JSONEncoder().encode(FitRegion(reason: .rolloffLow, lowHz: 20, highHz: 40)), as: UTF8.self)
        XCTAssertFalse(roll.contains("boostLimit") || roll.contains("shortfallDB"), roll)

        // A file from a later version with reasons and limits this version does not know still loads.
        var text = String(decoding: data, as: UTF8.self)
        text = text.replacingOccurrences(of: "\"boost-limited\"", with: "\"some-future-reason\"")
        let later = try JSONDecoder().decode(FitResult.self, from: Data(text.utf8))
        XCTAssertEqual(later.leftAloneRegions, r.leftAloneRegions.filter { $0.reason != .boostLimited })
        XCTAssertEqual(later.filters, r.filters)
        let futureLimit = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\"max-boost\"", with: "\"future-limit\"")
        let later2 = try JSONDecoder().decode(FitResult.self, from: Data(futureLimit.utf8))
        XCTAssertEqual(later2.leftAloneRegions.first { $0.reason == .boostLimited }?.boostLimit, nil)
        XCTAssertEqual(later2.leftAloneRegions.count, r.leftAloneRegions.count)
    }
}

import Foundation
import MPCore
import MPCurves
import MPFit
import XCTest
@testable import MPAppKit

/// T32: the wizard scores only the correctable band, explains what it left alone, and summarises the change.
@MainActor
final class T32HonestScoringAppTests: XCTestCase {
    /// The shape from the offscreen previews (docs/discovery.md §2): measured from 20 Hz, the speaker rolls off
    /// below ~45 Hz, plus a bass mode the fit can cut and a narrow room null it must not fill.
    func exampleMeasurement() -> FrequencyResponse {
        let g = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 96)
        let shape = [PEQFilter(kind: .highPass, frequency: 45, gainDB: 0, q: 0.707),
                     PEQFilter(kind: .peaking, frequency: 70, gainDB: 6, q: 5),
                     PEQFilter(kind: .peaking, frequency: 160, gainDB: -18, q: 10)]
        let c = FilterCascade.response(filters: shape, frequencies: g, sampleRate: 48_000)
        return FrequencyResponse(frequencies: g, magnitudeDB: c.magnitudeDB.map { $0 + 80 })
    }

    func exampleFit() -> (FrequencyResponse, FitResult, FrequencyResponse) {
        let m = exampleMeasurement()
        let cfg = WizardAnalysis.fitConfig(preset: .room, maxFilters: 10, maxBoostDB: 3, sampleRate: 48_000,
                                           usableRange: 20...20_000, clampToUsable: true)
        let fit = PEQFitter.fit(measurement: m, target: TargetCurve.flat.response(on: m.frequencies), config: cfg)
        // What a verification sweep through the correction measures: the measurement plus the filters.
        let corr = FilterCascade.response(filters: fit.filters, frequencies: m.frequencies, sampleRate: 48_000)
        let verified = FrequencyResponse(frequencies: m.frequencies, magnitudeDB: zip(m.magnitudeDB, corr.magnitudeDB).map(+))
        return (m, fit, verified)
    }

    func testVerifyFlipsFromFailToPassOnTheDocumentedShape() {
        let (_, fit, verified) = exampleFit()
        XCTAssertTrue(fit.leftAloneRegions.contains { $0.reason == .rolloffLow }, "\(fit.leftAloneRegions)")
        XCTAssertTrue(fit.leftAloneRegions.contains { $0.reason == .null }, "\(fit.leftAloneRegions)")

        let old = WizardAnalysis.verify(response: verified, target: .flat, band: fit.band, predicted: fit.predicted,
                                        toleranceDB: 3, quality: .pass)
        XCTAssertFalse(old.pass, "without regions the roll-off octaves fail: \(old.bands)")
        XCTAssertTrue(old.headline.hasPrefix("Fail"))

        let honest = WizardAnalysis.verify(response: verified, target: .flat, band: fit.band, predicted: fit.predicted,
                                           toleranceDB: 3, quality: .pass, regions: fit.leftAloneRegions)
        XCTAssertTrue(honest.pass, "\(honest.bands.map { ($0.centerFrequency, $0.maxAbsDB, $0.leftAlone?.reason.rawValue ?? "judged") })")
        XCTAssertTrue(honest.headline.hasPrefix("Pass — within ±3 dB of the target in every corrected octave"), honest.headline)
        XCTAssertTrue(honest.headline.contains("left alone by design"), honest.headline)
        // The bottom octave is left alone with the roll-off reason, never failed.
        let bottom = honest.bands.first { abs($0.centerFrequency - 1000.0 / 64) < 0.1 }
        XCTAssertEqual(bottom?.leftAlone?.reason, .rolloffLow)
        XCTAssertEqual(bottom?.pass, true)
        XCTAssertFalse(honest.leftAloneBands.isEmpty)
        // Correctable-band error is smaller than the full-band figure, which is kept.
        XCTAssertLessThan(honest.correctable?.rmsDB ?? 99, honest.rmsDB)
        XCTAssertEqual(honest.rmsDB, old.rmsDB, accuracy: 1e-12)
    }

    func testFitRMSUsesCorrectableBand() {
        let (_, fit, _) = exampleFit()
        XCTAssertLessThan(fit.correctableAfterStats.rmsDB, fit.after.rmsDB)
        // The correctable improvement is the honest one: larger relative to what is left.
        let fullGain = fit.before.rmsDB - fit.after.rmsDB
        let corrGain = fit.correctableBeforeStats.rmsDB - fit.correctableAfterStats.rmsDB
        XCTAssertGreaterThan(corrGain / max(fit.correctableBeforeStats.rmsDB, 1e-9), fullGain / max(fit.before.rmsDB, 1e-9))
    }

    func testPlotShadesRegionsWithCaptions() {
        let (m, fit, _) = exampleFit()
        let plot = PlotModel.response(raw: m, target: fit.alignedTarget, predicted: fit.predicted, usableRange: fit.band)
            .withRegions(fit.leftAloneRegions)
        XCTAssertFalse(plot.regions.isEmpty)
        XCTAssertTrue(plot.regions.contains { $0.reason == .null && $0.caption == "Dip at \(FitRegion.hz(fit.leftAloneRegions.first { $0.reason == .null }!.frequencyHz!)): room null — try moving the speaker" },
                      "\(plot.regions.map(\.caption))")
        XCTAssertTrue(plot.regions.contains { $0.reason == .rolloffLow && $0.caption.hasPrefix("Bass below ") })
        // Outside-band regions are not shaded (the trusted-range tint shows them).
        let withOutside = plot.withRegions([FitRegion(reason: .outsideBandHigh, lowHz: 16_000, highHz: 20_000)])
        XCTAssertEqual(withOutside.regions, [])
    }

    func testWizardShowsSummaryAndPassesRegionsToVerification() async throws {
        let mode = PEQFilter(kind: .peaking, frequency: 120, gainDB: 8, q: 4)
        let h = try Harness(audio: .loopback(gainDB: 20, noiseDBFS: -85, roomMode: mode)); defer { h.cleanup() }
        let app = await h.makeApp()
        let w = app.makeWizard()
        w.outputUID = Devices.virtualLoop.uid
        w.outputChannels = [0]
        w.inputUID = Devices.virtualLoop.uid
        w.inputChannel = 0
        w.targetID = TargetCurve.flat.id
        w.sweepDuration = 3
        w.goTo(.levelCheck)
        await w.playLevelCheck()
        await w.measureNextPosition()
        await w.runFit()
        let fit = try XCTUnwrap(w.fit)
        XCTAssertNotNil(fit.regions)
        XCTAssertEqual(w.changeSummaries.count, 1)
        XCTAssertTrue(w.changeSummaries[0].contains("peak at 1"), w.changeSummaries[0])   // the 120 Hz mode
        XCTAssertEqual(w.fitPlot?.regions.count, fit.leftAloneRegions.filter { !$0.isOutsideBand }.count)
        w.saveProfile()
        XCTAssertTrue(w.savedProfile?.notes.contains("correctable band") == true)
        await w.runVerification()
        let v = try XCTUnwrap(w.verification, "\(String(describing: w.error))")
        XCTAssertEqual(v.regions, fit.leftAloneRegions)
        XCTAssertTrue(v.pass, "\(v.bands)")
    }
}

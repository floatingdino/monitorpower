import Foundation
import MPCore
import MPCurves
import MPFit
import XCTest
@testable import MPAppKit

/// T51: spans a boost limit left short count as left alone by design in the wizard, its plots and its verdict.
@MainActor
final class T51BoostLimitedAppTests: XCTestCase {
    /// The wizard flow of `PreviewRenderer.renderAll` (wizard-1 … wizard-7) on the preview room.
    func runPreviewWizard() async throws -> MeasurementWizardModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MPT51-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let (env, _) = AppEnvironment.preview(root: root)
        let app = AppModel(environment: env)
        app.settings.update { $0.introAcknowledged = true; $0.engineEnabled = true; $0.setupAssistantSeen = true }
        await app.launch()
        addTeardownBlock { await MainActor.run { app.shutdown() } }
        let wizard = app.makeWizard()
        wizard.outputUID = PreviewDevices.interface.uid
        wizard.outputChannels = [1]
        wizard.inputUID = PreviewDevices.interface.uid
        wizard.inputChannel = 1
        wizard.loopbackChannel = 0
        wizard.physicalOutputConfirmed = true
        wizard.positions = 2
        wizard.sweepDuration = 3
        let calURL = root.appendingPathComponent("EMM-6 1234567.txt")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "*1000Hz\t-39.3\n20\t-1.8\n100\t0.3\n1000\t0.0\n8000\t2.3\n20000\t0.8\n".write(to: calURL, atomically: true, encoding: .utf8)
        wizard.importMicCal(from: calURL)
        wizard.goTo(.levelCheck)
        for _ in 0..<4 { wizard.raiseCeiling() }
        for _ in 0..<8 { wizard.raiseLevel() }
        await wizard.playLevelCheck()
        await wizard.measureNextPosition()
        await wizard.measureNextPosition()
        wizard.continueToResult()
        await wizard.runFit()
        wizard.profileName = "Studio monitors (measured)"
        wizard.saveProfile()
        await wizard.runVerification()
        return wizard
    }

    func testPreviewRoomVerifyPasses() async throws {
        let w = try await runPreviewWizard()
        let fit = try XCTUnwrap(w.fit, "\(String(describing: w.error))")
        let v = try XCTUnwrap(w.verification, "\(String(describing: w.error))")
        print("[T51] regions: \(fit.leftAloneRegions.map { "\($0.reason.rawValue) \(Int($0.lowHz))–\(Int($0.highHz)) \($0.boostLimit?.rawValue ?? "") short \($0.shortfallDB ?? 0) applied \($0.appliedBoostDB ?? 0)" })")
        print("[T51] filters: \(fit.filters.map { "\(Int($0.frequency)) \($0.gainDB) q\($0.q)" })")
        print("[T51] summary: \(w.changeSummaries)")
        print("[T51] bands: \(v.bands.map { "\($0.centerFrequency) \($0.maxAbsDB) \($0.pass) \($0.leftAlone?.reason.rawValue ?? "judged")" })")
        print("[T51] headline: \(v.headline)")
        print("[T51] fit rms correctable \(fit.correctableBeforeStats.rmsDB) → \(fit.correctableAfterStats.rmsDB), full \(fit.before.rmsDB) → \(fit.after.rmsDB)")
        // Both formerly failing octaves are now judged only on their correctable part and pass.
        let limited = fit.leftAloneRegions.filter { $0.reason == .boostLimited }
        XCTAssertTrue(limited.contains { $0.boostLimit == .rolloffRamp && $0.range.contains(46) }, "62.5 Hz octave: \(limited)")
        XCTAssertTrue(limited.contains { $0.range.contains(125) || $0.range.contains(140) }, "125 Hz octave: \(limited)")
        for c in [62.5, 125.0] {
            let b = try XCTUnwrap(v.bands.first { $0.centerFrequency == c })
            XCTAssertTrue(b.pass, "\(c) Hz: \(b)")
        }
        XCTAssertEqual(v.regions, fit.leftAloneRegions)
        XCTAssertTrue(w.verificationPlot?.regions.contains { $0.reason == .boostLimited } == true)
        XCTAssertLessThan(fit.correctableAfterStats.rmsDB, 0.5)
        XCTAssertTrue(v.pass, v.headline)
    }
}

@MainActor
final class T51BoostLimitedPlotTests: XCTestCase {
    func limited(_ f: Double, applied: Double = 3) -> FitRegion {
        FitRegion(reason: .boostLimited, lowHz: f / 1.2, highHz: f * 1.2, frequencyHz: f, boostLimit: .perFilter,
                  boostLimitDB: 3, shortfallDB: 2.4, appliedBoostDB: applied)
    }

    func testCaptionsGroupSeveralBoostLimitedRegions() {
        let one = [PlotRegion(limited(125))]
        XCTAssertEqual(ResponsePlotView.regionCaptionLines(one),
                       ["Dip at 125 Hz: more boost than the +3 dB limit allows — raise the Boost setting to fill it"])
        let regions = [FitRegion(reason: .rolloffLow, lowHz: 20, highHz: 41, frequencyHz: 38), limited(125), limited(400),
                       FitRegion(reason: .null, lowHz: 150, highHz: 170, frequencyHz: 160, depthDB: -15)].map(PlotRegion.init)
        let lines = ResponsePlotView.regionCaptionLines(regions)
        XCTAssertEqual(lines.count, 3, "\(lines)")
        XCTAssertTrue(lines.contains("2 spans short of the target (125 Hz, 400 Hz): they need more boost than the fit's limits allow"), "\(lines)")
        XCTAssertTrue(lines.contains { $0.hasPrefix("Bass below 41 Hz") })
        XCTAssertTrue(lines.contains { $0.hasPrefix("Dip at 160 Hz") })
    }

    func testVerifyListsAPartlyLiftedSpanAsLeftShort() {
        let g = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 48)
        // 4 dB short around 125 Hz (one octave wide), on target elsewhere.
        let resp = FrequencyResponse(frequencies: g, magnitudeDB: g.map { $0 > 88 && $0 < 177 ? -4 : 0 })
        let region = FitRegion(reason: .boostLimited, lowHz: 86, highHz: 180, frequencyHz: 125, boostLimit: .perFilter,
                               boostLimitDB: 3, shortfallDB: 4, appliedBoostDB: 3)
        let failing = WizardAnalysis.verify(response: resp, target: .flat, band: 20...20_000, predicted: nil, toleranceDB: 3, quality: .pass)
        XCTAssertFalse(failing.pass)
        let v = WizardAnalysis.verify(response: resp, target: .flat, band: 20...20_000, predicted: nil, toleranceDB: 3,
                                      quality: .pass, regions: [region])
        XCTAssertTrue(v.pass, v.headline)
        let band = v.bands.first { $0.centerFrequency == 125 }
        XCTAssertEqual(band?.leftAlone?.reason, .boostLimited)
        XCTAssertEqual(band?.leftAlone?.verdictPhrase, "left short by design")
        XCTAssertEqual(limited(125, applied: 0).verdictPhrase, "left alone by design")
        let plot = PlotModel.response(raw: resp, target: nil, predicted: nil, usableRange: nil).withRegions([region])
        XCTAssertEqual(plot.regions.map(\.reason), [.boostLimited])
    }
}

import Accessibility
import Foundation
import MPCore
import XCTest
@testable import MPAppKit

/// T40: chart text summaries, Audio Graph descriptors, display smoothing, series styles, persisted smoothing.
final class T40ChartAccessibilityTests: XCTestCase {
    /// ~200 log-spaced points over 20 Hz–20 kHz plus the exact frequencies the tests put features at.
    private func grid(_ extra: [Double] = [50, 120]) -> [Double] {
        (FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, count: 200) + extra).sorted()
    }

    /// Gaussian bump on a log-frequency axis: `db` at `f0`, `sigma` octaves wide.
    private func bump(_ f: Double, _ f0: Double, _ db: Double, sigma: Double = 0.1) -> Double {
        let o = log2(f / f0)
        return db * exp(-o * o / (2 * sigma * sigma))
    }

    private func response(_ freqs: [Double], _ fn: (Double) -> Double) -> FrequencyResponse {
        FrequencyResponse(frequencies: freqs, magnitudeDB: freqs.map(fn))
    }

    // MARK: Summary text

    func testSummaryNamesPeakDipAndSpanWithinTarget() {
        let f = grid()
        let measured = PlotTrace(label: "Measured", role: .measurement,
                                 response: response(f) { self.bump($0, 50, 6) + self.bump($0, 120, -7) })
        let target = PlotTrace(label: "Target", role: .target, response: response(f) { _ in 0 })
        let line = PlotSummary.describe(measured, target: target, band: nil)
        XCTAssertTrue(line.hasPrefix("Measured: peaks +6 dB at 50 Hz, dips −7 dB at 120 Hz; within ±1 dB of target from "), line)
        XCTAssertTrue(line.hasSuffix(" to 20 kHz"), line)

        let text = PlotSummary.text(for: PlotModel(traces: [measured, target]))
        XCTAssertTrue(text.contains("Measured: peaks +6 dB at 50 Hz"), text)
        XCTAssertTrue(text.contains("Target: flat."), text)
    }

    func testSummaryOfCurveOnTargetAndOfTargetAndCorrection() {
        let f = grid()
        let tilt: (Double) -> Double = { 4 - 7 * log10($0 / 20) / 3 }   // +4 dB at 20 Hz … −3 dB at 20 kHz
        let target = PlotTrace(label: "Target", role: .target, response: response(f, tilt))
        let verified = PlotTrace(label: "Verified", role: .verification, response: response(f) { tilt($0) + 0.4 * sin(log($0)) })
        let eq = PlotTrace(label: "Correction", role: .correction,
                           response: response(f) { self.bump($0, 50, 4) + self.bump($0, 120, -8) })
        XCTAssertEqual(PlotSummary.describe(verified, target: target, band: nil),
                       "Verified: no peaks or dips over 3 dB from target; within ±1 dB of target from 20 Hz to 20 kHz")
        XCTAssertEqual(PlotSummary.describe(target, target: nil, band: nil), "Target: from +4 dB at 20 Hz to −3 dB at 20 kHz")
        let c = PlotSummary.describe(eq, target: nil, band: nil)
        XCTAssertTrue(c.hasPrefix("Correction: boosts up to +4 dB at 50 Hz, cuts up to −"), c)
        XCTAssertTrue(c.hasSuffix(" at 120 Hz"), c)
    }

    func testSummaryWithoutTargetAndLimitedToTrustedRange() {
        let f = grid([30, 1000])
        let m = PlotTrace(label: "Measured", role: .measurement,
                          response: response(f) { self.bump($0, 30, 9) + self.bump($0, 1000, -5) })
        // No target: relative to the plot's 0 dB level.
        let all = PlotSummary.describe(m, target: nil, band: nil)
        XCTAssertTrue(all.hasPrefix("Measured: peaks +9 dB at 30 Hz, dips −5 dB at 1 kHz; within ±1 dB from "), all)
        // Trusted range from 60 Hz: the 30 Hz peak is not mentioned.
        let model = PlotModel(traces: [m], usableRange: 60...20_000)
        let text = PlotSummary.text(for: model)
        XCTAssertTrue(text.hasPrefix("Measured: dips −5 dB at 1 kHz;"), text)
        XCTAssertTrue(text.contains("Trusted range 60 Hz – 20 kHz."), text)
    }

    func testSummaryOfEmptyAndFlatPlots() {
        let model = PlotModel(traces: [PlotTrace(label: "Measured", role: .measurement, response: response(grid()) { _ in 0 })])
        XCTAssertEqual(PlotSummary.text(for: model), "Measured: no peaks or dips over 3 dB; within ±1 dB from 20 Hz to 20 kHz.")
        XCTAssertEqual(ResponsePlotView.accessibilityLabel(model), "Frequency response plot: Measured")
        XCTAssertEqual(PlotSummary.text(for: PlotModel(traces: [])), "No data.")
    }

    // MARK: Chart descriptor

    func testChartDescriptorAxesSeriesAndPointCounts() throws {
        let f = FrequencyGrid.logSpaced(fmin: 10, fmax: 24_000, pointsPerOctave: 96)
        let raw = response(f) { 3 * sin(log($0)) }
        let model = PlotModel.response(raw: raw, target: response(f) { _ in 0 }, predicted: raw, verification: raw)
        let d = PlotAccessibility.chartDescriptor(for: model)
        XCTAssertEqual(d.title, "Frequency response")
        XCTAssertEqual(d.summary, PlotSummary.text(for: model))
        let x = try XCTUnwrap(d.xAxis as? AXNumericDataAxisDescriptor)
        XCTAssertEqual(x.title, "Frequency")
        XCTAssertEqual(x.scaleType, .log10)
        XCTAssertEqual(x.range, 20...20_000)
        XCTAssertEqual(x.valueDescriptionProvider(1000), "1 kHz")
        let y = try XCTUnwrap(d.yAxis)
        XCTAssertEqual(y.title, "Level")
        XCTAssertEqual(y.range, model.dbRange)
        XCTAssertEqual(y.scaleType, .linear)
        XCTAssertEqual(d.series.map(\.name), ["Measured", "Target", "Predicted", "Verified"])
        XCTAssertEqual(d.series.map { $0.dataPoints.count }, model.traces.map { $0.points.count })
        XCTAssertTrue(d.series.allSatisfy(\.isContinuous))
    }

    // MARK: Smoothing

    func testDisplaySmoothingReusesMPCoreAndNoneIsIdentity() {
        let f = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 48)
        let r = response(f) { 2 * sin(7 * log($0)) }
        XCTAssertEqual(DisplaySmoothing.none.apply(to: r), r)
        XCTAssertEqual(DisplaySmoothing.sixthOctave.apply(to: r), r.smoothed(octaveFraction: 6))
        XCTAssertEqual(DisplaySmoothing.thirdOctave.apply(to: r), r.smoothed(octaveFraction: 3))
        XCTAssertEqual(DisplaySmoothing.psychoacoustic.apply(to: r), PsychoacousticSmoothing.apply(to: r))
        XCTAssertEqual(DisplaySmoothing.default, .sixthOctave)
        XCTAssertEqual(Set(DisplaySmoothing.allCases.map(\.title)).count, 4)
    }

    func testPsychoacousticBandwidth() {
        XCTAssertEqual(PsychoacousticSmoothing.bandwidthOctaves(at: 50), 1.0 / 3, accuracy: 1e-12)
        XCTAssertEqual(PsychoacousticSmoothing.bandwidthOctaves(at: 100), 1.0 / 3, accuracy: 1e-12)
        XCTAssertEqual(PsychoacousticSmoothing.bandwidthOctaves(at: 1000), 1.0 / 6, accuracy: 1e-12)
        XCTAssertEqual(PsychoacousticSmoothing.bandwidthOctaves(at: 8000), 1.0 / 6, accuracy: 1e-12)
        XCTAssertEqual(PsychoacousticSmoothing.bandwidthOctaves(at: 1000 / sqrt(10)), 0.25, accuracy: 1e-9)
    }

    func testPsychoacousticKeepsFlatFlatAndWeightsPeaksOverDips() {
        let f = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 96)
        let flat = PsychoacousticSmoothing.apply(to: response(f) { _ in -3 })
        XCTAssertTrue(flat.magnitudeDB.allSatisfy { abs($0 + 3) < 1e-9 })
        XCTAssertEqual(flat.frequencies, f)

        // Equal-size narrow peak and dip: the cubic mean keeps more of the peak than of the dip.
        let peak = PsychoacousticSmoothing.apply(to: response(f) { self.bump($0, 3000, 10, sigma: 0.03) })
        let dip = PsychoacousticSmoothing.apply(to: response(f) { self.bump($0, 3000, -10, sigma: 0.03) })
        let p = peak.magnitude(at: 3000)!, d = dip.magnitude(at: 3000)!
        XCTAssertGreaterThan(p, 0); XCTAssertLessThan(d, 0)
        XCTAssertLessThan(p, 10); XCTAssertGreaterThan(d, -10)
        XCTAssertGreaterThan(p, -d + 1)

        // Above 1 kHz the band equals 1/6 octave, and a cubic mean is never below the power (quadratic) mean.
        let r = response(f) { 6 * sin(11 * log($0)) }
        let psy = PsychoacousticSmoothing.apply(to: r), six = r.smoothed(octaveFraction: 6)
        for i in f.indices where f[i] >= 1200 && f[i] <= 16_000 {
            XCTAssertGreaterThanOrEqual(psy.magnitudeDB[i], six.magnitudeDB[i] - 0.05, "\(f[i]) Hz")
        }
    }

    func testDisplaySmoothingIsDisplayOnly() {
        let f = FrequencyGrid.logSpaced(fmin: 10, fmax: 24_000, pointsPerOctave: 96)
        let raw = response(f) { 4 * sin(9 * log($0)) + self.bump($0, 80, 8, sigma: 0.05) }
        let target = response(f) { _ in 0 }
        let model = PlotModel.response(raw: raw, target: target, predicted: raw)
        XCTAssertTrue(model.hasSmoothableTraces)
        XCTAssertEqual(model.traces.map(\.smoothing), [.sixthOctave, nil, .sixthOctave])
        XCTAssertEqual(model.displayed(with: .sixthOctave), model)

        let none = model.displayed(with: .none)
        XCTAssertEqual(none.traces[1], model.traces[1], "target is not re-smoothed")
        XCTAssertEqual(none.traces[0].source, model.traces[0].source, "the kept data never changes")
        XCTAssertNotEqual(none.traces[0].points, model.traces[0].points)
        let peakNone = none.traces[0].points.map(\.db).max()!, peakSix = model.traces[0].points.map(\.db).max()!
        XCTAssertGreaterThan(peakNone, peakSix)
        XCTAssertEqual(none.displayed(with: .sixthOctave).traces, model.traces)

        // Plots without smoothable curves are untouched; a given dB range is kept.
        let eq = PlotModel.correctionOnly(target)
        XCTAssertFalse(eq.hasSmoothableTraces)
        XCTAssertEqual(eq.displayed(with: .none), eq)
        let fixed = PlotModel(traces: [PlotTrace(label: "M", role: .measurement, unsmoothed: raw)], dbRange: -40...40)
        XCTAssertEqual(fixed.displayed(with: .none).dbRange, -40...40)
    }

    func testCompactKeepsShortResponsesAndShrinksLongOnes() {
        let short = response(FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 24)) { _ in 1 }
        XCTAssertEqual(PlotTrace.compact(short), short)
        let fft = (1...32_768).map { Double($0) * 24_000 / 32_768 }
        let long = response(fft) { _ in 2 }
        let c = PlotTrace.compact(long)
        XCTAssertLessThan(c.count, 1100)
        XCTAssertGreaterThanOrEqual(c.frequencies.first!, 14)
        XCTAssertLessThanOrEqual(c.frequencies.last!, 28_000)
        XCTAssertTrue(c.magnitudeDB.allSatisfy { abs($0 - 2) < 1e-6 })
    }

    // MARK: Series styles

    func testPaletteEntriesAreDistinctAndContrastInBothAppearances() {
        let p = SeriesStyle.palette
        XCTAssertEqual(Set(p.map(\.dash)).count, p.count, "dash patterns")
        XCTAssertEqual(Set(p.map(\.marker)).count, p.count, "markers")
        XCTAssertEqual(Set(p.map(\.light)).count, p.count, "light colours")
        XCTAssertEqual(Set(p.map(\.dark)).count, p.count, "dark colours")
        for s in p {
            for bg in SeriesStyle.lightBackgrounds { XCTAssertGreaterThanOrEqual(s.light.contrast(with: bg), 3, "\(s.marker) light") }
            for bg in SeriesStyle.darkBackgrounds { XCTAssertGreaterThanOrEqual(s.dark.contrast(with: bg), 3, "\(s.marker) dark") }
        }
        XCTAssertEqual(Set(TraceRole.allCases.map { SeriesStyle.default(for: $0) }).count, TraceRole.allCases.count)
    }

    func testEverySeriesInAPlotGetsItsOwnStyle() {
        let f = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 12)
        let r = response(f) { _ in 0 }
        let plots = [
            PlotModel.response(raw: r, target: r, predicted: r, correction: r, verification: r),
            PlotModel.stereoResponse(left: r, right: r, target: r, predictedLeft: r, predictedRight: r),
            PlotModel.micCalibration(calibration: r, unheld: r, trustedRange: 30...16_000),
        ]
        for m in plots {
            let s = m.seriesStyles
            XCTAssertEqual(s.count, m.traces.count)
            XCTAssertEqual(Set(s.map(\.dash)).count, s.count)
            XCTAssertEqual(Set(s.map(\.marker)).count, s.count)
        }
        // Predicted and Verified (which can overlap exactly) differ in dash and marker.
        let pv = plots[0].seriesStyles
        XCTAssertNotEqual(pv[2].dash, pv[4].dash)
        XCTAssertNotEqual(pv[2].marker, pv[4].marker)
        // Duplicate roles fall back to unused palette entries.
        let dup = SeriesStyle.assign([.measurement, .measurement, .measurement, .target])
        XCTAssertEqual(Set(dup).count, 4)
        XCTAssertEqual(dup[0], SeriesStyle.default(for: .measurement))
        XCTAssertEqual(dup[3], SeriesStyle.default(for: .target))
    }

    func testMarkersOfOverlappingSeriesAreStaggered() {
        let pts = (0..<240).map { PlotPoint(id: $0, frequency: 20 * pow(1000, Double($0) / 239), db: 0) }
        let a = ResponsePlotView.markerPoints(pts, series: 0, of: 2, compact: false).map(\.id)
        let b = ResponsePlotView.markerPoints(pts, series: 1, of: 2, compact: false).map(\.id)
        XCTAssertGreaterThanOrEqual(a.count, 6)
        XCTAssertTrue(Set(a).isDisjoint(with: b))
    }

    // MARK: Persistence

    @MainActor
    func testSmoothingSettingPersists() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("T40-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("settings.json")
        let prefs = PlotDisplayPreferences(store: SettingsStore(url: url))
        XCTAssertEqual(prefs.smoothing, .sixthOctave)
        prefs.smoothing = .psychoacoustic
        XCTAssertEqual(SettingsStore(url: url).settings.plotSmoothing, .psychoacoustic)
        XCTAssertEqual(PlotDisplayPreferences(store: SettingsStore(url: url)).smoothing, .psychoacoustic)

        // Older files (no key) and unknown values fall back to the default.
        try Data(#"{"schemaVersion":1,"engineEnabled":true}"#.utf8).write(to: url)
        XCTAssertEqual(SettingsStore(url: url).settings.plotSmoothing, .sixthOctave)
        XCTAssertTrue(SettingsStore(url: url).settings.engineEnabled)
        try Data(#"{"plotSmoothing":"1/24"}"#.utf8).write(to: url)
        XCTAssertEqual(SettingsStore(url: url).settings.plotSmoothing, .sixthOctave)
        XCTAssertEqual(PlotDisplayPreferences(store: nil).smoothing, .sixthOctave)
    }
}

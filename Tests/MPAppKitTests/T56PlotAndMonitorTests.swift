import Foundation
import MPCore
import MPEngine
import XCTest
@testable import MPAppKit

/// T56: response-plot difference view and hierarchy, live spectrum ballistics, output meter tracking and scale, the
/// spectrum service seam.
final class T56PlotAndMonitorTests: XCTestCase {
    private let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 24)
    private func r(_ f: (Double) -> Double) -> FrequencyResponse { FrequencyResponse(frequencies: grid, magnitudeDB: grid.map(f)) }
    private func tilt(_ x: Double) -> Double { -1.0 * log2(x / 1000) }

    // MARK: Difference view

    func testCloseToTargetPrefersTheDifferenceViewWithATightRange() throws {
        let target = r(tilt)
        let raw = r { self.tilt($0) + 1.2 * sin(3 * log($0)) }
        let pred = r { self.tilt($0) + 0.3 * sin(3 * log($0)) }
        let m = PlotModel.response(raw: raw, target: target, predicted: pred)
        XCTAssertTrue(m.canShowDeviation)
        XCTAssertTrue(m.prefersDeviation)
        XCTAssertTrue(m.showsDeviation(.automatic))
        XCTAssertFalse(m.showsDeviation(.level))
        let d = try XCTUnwrap(m.deviation())
        XCTAssertTrue(d.isDeviation)
        XCTAssertEqual(d.dbRange, -3...3)
        XCTAssertTrue(d.target!.points.allSatisfy { $0.db == 0 })
        // Measured minus target ≈ the ripple (both 1/6-octave smoothed / level-aligned the same way).
        let meas = try XCTUnwrap(d.traces.first { $0.role == .measurement })
        XCTAssertLessThan(meas.points.map { abs($0.db) }.max()!, 1.5)
        XCTAssertEqual(d.heroTrace?.label, "Predicted")
    }

    func testRoughRoomStaysInTheLevelViewAndPicksAWiderRangeWhenAsked() throws {
        func bump(_ x: Double, _ f0: Double, _ db: Double) -> Double { let o = log2(x / f0); return db * exp(-o * o / 0.08) }
        let m = PlotModel.response(raw: r { self.tilt($0) + bump($0, 50, 9) + bump($0, 120, -10) + bump($0, 3000, 5) },
                                   target: r(tilt), predicted: r(tilt))
        XCTAssertFalse(m.prefersDeviation)
        XCTAssertFalse(m.showsDeviation(.automatic))
        XCTAssertTrue(m.showsDeviation(.difference))
        let d = try XCTUnwrap(m.deviation())
        XCTAssertGreaterThanOrEqual(d.dbRange.upperBound, 10)
        XCTAssertEqual(d.dbRange.lowerBound, -d.dbRange.upperBound)
    }

    func testDifferenceViewNeedsATargetAndDropsEQCurves() {
        let eq = PlotModel.correctionOnly(r { _ in 2 })
        XCTAssertFalse(eq.canShowDeviation)
        XCTAssertNil(eq.deviation())
        let withEQ = PlotModel.response(raw: r(tilt), target: r(tilt), predicted: nil, correction: r { _ in 1 })
        XCTAssertFalse(withEQ.deviation()!.traces.contains { $0.role == .correction })
    }

    func testHeroIsTheCorrectedCurve() {
        let x = r { _ in 0 }
        XCTAssertEqual(PlotModel.response(raw: x, target: x, predicted: x, verification: x).heroTrace?.role, .verification)
        XCTAssertEqual(PlotModel.response(raw: x, target: x, predicted: x).heroTrace?.role, .predicted)
        XCTAssertEqual(PlotModel.response(raw: x, target: x, predicted: nil).heroTrace?.role, .measurement)
        XCTAssertNil(PlotModel.stereoResponse(left: x, right: x, target: x).heroTrace)
    }

    func testFillToTargetAndToleranceBand() {
        let m = PlotModel.response(raw: nil, target: r { _ in 0 }, predicted: r { $0 < 1000 ? 2 : -1 })
        let hero = m.heroTrace!
        let fill = m.fillToTarget(hero)
        XCTAssertEqual(fill.count, hero.points.count)
        XCTAssertTrue(fill.allSatisfy { $0.low <= $0.high })
        let band = m.targetBand()
        XCTAssertEqual(band.first.map { $0.high - $0.low } ?? 0, 2 * PlotModel.targetToleranceDB, accuracy: 1e-9)
    }

    func testGridStepGivesAFewLines() {
        XCTAssertEqual(PlotModel.gridStep(for: -3...3, compact: false), 1)
        XCTAssertEqual(PlotModel.gridStep(for: -6...6, compact: false), 2)
        XCTAssertEqual(PlotModel.gridStep(for: -15...15, compact: false), 5)
        XCTAssertEqual(PlotModel.gridStep(for: -15...15, compact: true), 10)
        XCTAssertEqual(ResponsePlotView.axisDB(-6), "−6")
        XCTAssertEqual(ResponsePlotView.axisDB(1.5), "1.5")
    }

    func testAccessibilityStillDescribesTheLevelData() {
        let m = PlotModel.response(raw: r(tilt), target: r(tilt), predicted: nil)
        XCTAssertEqual(ResponsePlotView.accessibilityLabel(m), "Frequency response plot: Measured, Target")
        XCTAssertTrue(PlotSummary.text(for: m).contains("Target: from"))
    }

    // MARK: Spectrum ballistics

    private func snap(_ levels: [Double]) -> SpectrumSnapshot {
        SpectrumSnapshot(frequencies: (0..<levels.count).map { 100 * Double($0 + 1) }, levelsDB: levels, bandsPerOctave: 6, sampleRate: 48_000)
    }

    func testBallisticsAttackFastReleaseSlowAndHoldPeaks() {
        let b = SpectrumBallistics()
        let t0 = Date()
        b.update(snap([-60, -60]), at: t0)
        XCTAssertEqual(b.levels, [-60, -60])
        b.update(snap([-20, -60]), at: t0.addingTimeInterval(0.2))            // attack: 8 time constants
        XCTAssertEqual(b.levels[0], -20, accuracy: 0.05)
        b.update(snap([-80, -60]), at: t0.addingTimeInterval(0.45))           // release: 24 dB/s × 0.25 s
        XCTAssertEqual(b.levels[0], -26, accuracy: 0.05)
        XCTAssertEqual(b.peaks[0], -20, accuracy: 0.05, "held")
        for i in 1...12 { b.update(snap([-80, -60]), at: t0.addingTimeInterval(0.45 + 0.25 * Double(i))) }
        XCTAssertEqual(b.levels[0], -80, accuracy: 0.01)
        XCTAssertLessThan(b.peaks[0], -20.5, "peak falls after the hold time")
        XCTAssertGreaterThanOrEqual(b.peaks[0], b.levels[0])
        // Stopped: everything falls toward the floor.
        for i in 1...20 { b.update(nil, at: t0.addingTimeInterval(4 + 0.25 * Double(i))) }
        XCTAssertEqual(b.levels[1], b.floorDB, accuracy: 0.01)
    }

    func testReduceMotionJumpsStraightToTheSnapshot() {
        let b = SpectrumBallistics()
        let t0 = Date()
        b.update(snap([-20]), at: t0, animated: false)
        b.update(snap([-70]), at: t0.addingTimeInterval(1), animated: false)
        XCTAssertEqual(b.levels, [-70]); XCTAssertEqual(b.peaks, [-70])
    }

    // MARK: Output meter

    func testMeterScaleIsIECDeflection() {
        XCTAssertEqual(MeterScale.fraction(0), 1)
        XCTAssertEqual(MeterScale.fraction(-20), 0.5, accuracy: 1e-9)
        XCTAssertEqual(MeterScale.fraction(-30), 0.3, accuracy: 1e-9)
        XCTAssertEqual(MeterScale.fraction(-70), 0)
        XCTAssertEqual(MeterScale.fraction(nil), 0)
        XCTAssertEqual(MeterScale.fraction(6), 1)
        let xs = stride(from: -80.0, through: 0, by: 0.5).map { MeterScale.fraction($0) }
        XCTAssertEqual(xs, xs.sorted())
        XCTAssertEqual(MeterReading.number(-14.24), "−14.2")
        XCTAssertEqual(MeterReading.number(-120), "—")
    }

    func testMeterTrackerHoldsPeaksAndFlagsTheLimiter() {
        let t = OutputMeterTracker()
        let t0 = Date()
        t.update(peakDBFS: -6, limitedFrames: 10, running: true, at: t0)
        XCTAssertEqual(t.peakHoldDB, -6)
        XCTAssertFalse(t.limiting, "a counter that was already non-zero is not 'now'")
        XCTAssertTrue(t.limitedSinceStart)
        t.update(peakDBFS: -20, limitedFrames: 10, running: true, at: t0.addingTimeInterval(1))
        XCTAssertEqual(t.peakHoldDB, -6, "held")
        t.update(peakDBFS: -20, limitedFrames: 500, running: true, at: t0.addingTimeInterval(2))
        XCTAssertTrue(t.limiting)
        XCTAssertLessThan(t.peakHoldDB!, -6, "falls after the hold time")
        t.update(peakDBFS: -20, limitedFrames: 500, running: true, at: t0.addingTimeInterval(4))
        XCTAssertFalse(t.limiting, "lingers 1.5 s only")
        XCTAssertEqual(t.peakHoldDB!, -20, accuracy: 0.01)
        t.update(peakDBFS: nil, limitedFrames: 0, running: false, at: t0.addingTimeInterval(5))
        XCTAssertNil(t.peakHoldDB)
        XCTAssertFalse(t.limitedSinceStart)
    }

    // MARK: Service seam

    func testSyntheticSpectrumAndEngineSeams() {
        let s = SpectrumSnapshot.synthetic(bandsPerOctave: 6)
        XCTAssertTrue(s.isSynthetic)
        XCTAssertEqual(s.frequencies, SpectrumSnapshot.bandCentres(bandsPerOctave: 6))
        XCTAssertTrue(s.levelsDB.allSatisfy { $0 < 0 && $0 > -100 })
        XCTAssertEqual(InertEngine().outputSpectrum(bandsPerOctave: 3)?.isSynthetic, true)
        XCTAssertNil(FakeEngine(output: nil).outputSpectrum(bandsPerOctave: 6), "protocol default")
    }

    @MainActor
    func testAppModelPassesTheSpectrumThrough() async throws {
        let env = try Harness()
        defer { env.cleanup() }
        let app = await env.makeApp()
        XCTAssertNil(app.liveOutputSpectrum(), "fake engine has no capture")
        let safe = try Harness(safeMode: true)
        defer { safe.cleanup() }
        var e = safe.environment
        e.engine = InertEngine()
        let inert = AppModel(environment: e)
        XCTAssertEqual(inert.liveOutputSpectrum(bandsPerOctave: 6)?.isSynthetic, true)
    }

    // MARK: Live overlay (T56 follow-up)

    func testLevelOffsetPutsTheMusicOnTheTargetOver200HzTo2kHz() throws {
        let f = SpectrumSnapshot.bandCentres(bandsPerOctave: 6)
        let music = f.map { -30 - 2 * log2($0 / 1000) }          // −30 dB at 1 kHz, falling 2 dB/oct
        let target = (0..<40).map { PlotPoint(id: $0, frequency: 20 * pow(1000, Double($0) / 39), db: 3) }
        let o = try XCTUnwrap(SpectrumAlignment.levelOffset(frequencies: f, levels: music, reference: target))
        let mid = zip(f, music).filter { (200.0...2000).contains($0.0) }.map(\.1)
        XCTAssertEqual(o, 3 - mid.reduce(0, +) / Double(mid.count), accuracy: 1e-9)
        // Silence (or no reference in the band) gives no offset.
        XCTAssertNil(SpectrumAlignment.levelOffset(frequencies: f, levels: f.map { _ in -120 }, reference: target))
        XCTAssertNil(SpectrumAlignment.levelOffset(frequencies: f, levels: music, reference: []))
    }

    func testAlignmentEasesSlowly() {
        let a = SpectrumAlignment()
        let t0 = Date()
        XCTAssertEqual(a.update(toward: 10, at: t0), 10, "first value jumps")
        let after1s = a.update(toward: 0, at: t0.addingTimeInterval(1))!
        XCTAssertEqual(after1s, 10 * exp(-1 / 2.5), accuracy: 1e-9)
        XCTAssertEqual(a.update(toward: nil, at: t0.addingTimeInterval(2)), after1s, "silence holds the offset")
        a.reset()
        XCTAssertNil(a.offset)
    }

    func testRelativeToTargetIsSmoothedMusicMinusTarget() {
        let f = SpectrumSnapshot.bandCentres(bandsPerOctave: 6)
        let target = f.enumerated().map { PlotPoint(id: $0, frequency: $1, db: -log2($1 / 1000)) }
        let rel = SpectrumAlignment.relativeToTarget(frequencies: f, levels: target.map { $0.db + 5 }, reference: target)
        XCTAssertEqual(rel.frequencies.count, f.count)
        XCTAssertTrue(rel.levels.allSatisfy { abs($0 - 5) < 1e-6 })
        let alt = SpectrumAlignment.relativeToTarget(frequencies: f, levels: f.indices.map { target[$0].db + ($0 % 2 == 0 ? 3 : -3) },
                                                     reference: target)
        XCTAssertLessThan(alt.levels[10..<50].map(abs).max()!, 1.0, "±3 dB band-to-band texture smoothed away")
    }

    @MainActor
    func testOverlayLayerSitsOnTheTargetAndTheOverlayForcesLevelView() {
        let target = r(tilt)
        let near = PlotModel.response(raw: r { self.tilt($0) + 0.5 }, target: target, predicted: r(tilt))
        XCTAssertTrue(near.prefersDeviation)
        XCTAssertTrue(ResponsePlotView.liveOverlayForcesLevel)
        let f = SpectrumSnapshot.bandCentres(bandsPerOctave: 6)
        let music = f.map { _ in -40.0 }
        let layer = LiveSpectrumOverlay.layer(frequencies: f, levels: music, peaks: music, plot: near,
                                              alignment: SpectrumAlignment(), at: Date())!
        let tmid = near.target!.points.filter { (200.0...2000).contains($0.frequency) }.map(\.db)
        let lmid = zip(layer.frequencies, layer.levels).filter { (200.0...2000).contains($0.0) }.map(\.1)
        XCTAssertEqual(lmid.reduce(0, +) / Double(lmid.count), tmid.reduce(0, +) / Double(tmid.count), accuracy: 1e-9)
        // Difference view (only if the overlay were allowed to follow it): music minus target, centred on 0.
        let d = near.deviation()!
        XCTAssertNotNil(d.deviationReference)
        let dl = LiveSpectrumOverlay.layer(frequencies: f, levels: music, peaks: music, plot: d, alignment: SpectrumAlignment(), at: Date())!
        let dmid = zip(dl.frequencies, dl.levels).filter { (200.0...2000).contains($0.0) }.map(\.1)
        XCTAssertEqual(dmid.reduce(0, +) / Double(dmid.count), 0, accuracy: 1e-9)
        // Silent output: no layer.
        XCTAssertNil(LiveSpectrumOverlay.layer(frequencies: f, levels: f.map { _ in -120 }, peaks: f.map { _ in -120 }, plot: near,
                                               alignment: SpectrumAlignment(), at: Date()))
        // No target: no layer.
        XCTAssertNil(LiveSpectrumOverlay.layer(frequencies: f, levels: music, peaks: music, plot: .correctionOnly(r { _ in 1 }),
                                               alignment: SpectrumAlignment(), at: Date()))
    }
}

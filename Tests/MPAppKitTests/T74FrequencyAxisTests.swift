import CoreGraphics
import XCTest
@testable import MPAppKit

/// T74: the shared log-frequency axis (grid lines, label thinning), the plot ↔ value mapping and the hover crosshair's
/// value logic.
final class T74FrequencyAxisTests: XCTestCase {
    // MARK: Grid lines

    func testGridlinesFollowTheAudioLogAxis() {
        let g = FrequencyAxis.gridlines()
        let f = g.map(\.frequency)
        XCTAssertEqual(f, [30, 40, 50, 60, 70, 80, 90,
                           100, 200, 300, 400, 500, 600, 700, 800, 900,
                           1000, 2000, 3000, 4000, 5000, 6000, 7000, 8000, 9000,
                           10_000])
        // 20 Hz and 20 kHz are the plot's edges, not grid lines.
        XCTAssertFalse(f.contains(20)); XCTAssertFalse(f.contains(20_000))
        XCTAssertEqual(g.filter(\.isMajor).map(\.frequency), [100, 1000, 10_000])
    }

    // MARK: Labels

    private func spans(_ labels: [Double], width: CGFloat) -> [ClosedRange<CGFloat>] {
        labels.map { FrequencyAxis.labelSpan($0, width: width) }
    }

    func testWideAxisLabelsEveryStandardFrequency() {
        XCTAssertEqual(FrequencyAxis.labels(width: 650), [20, 50, 100, 200, 500, 1000, 2000, 5000, 10_000, 20_000])
    }

    func testNarrowAxisDropsWholeTiersButKeepsTheDecades() {
        // Compact menu-bar plot (~295 pt): the 20 kHz edge collides with 10k and is dropped; the rest fit.
        let compact = FrequencyAxis.labels(width: 295)
        XCTAssertTrue([20, 100, 1000, 10_000].allSatisfy(compact.contains), "\(compact)")
        // Narrower: the 2-5-tiers go, the decades stay.
        let tiny = FrequencyAxis.labels(width: 120)
        XCTAssertTrue([100, 1000, 10_000].allSatisfy(tiny.contains), "\(tiny)")
        XCTAssertFalse(tiny.contains(200)); XCTAssertFalse(tiny.contains(50))
        // A tier is all or nothing: 50 is never shown without 500 and 5k.
        for w in stride(from: 60.0, through: 900, by: 7) {
            let l = FrequencyAxis.labels(width: CGFloat(w))
            XCTAssertEqual(l.contains(50), l.contains(500), "width \(w)")
            XCTAssertEqual(l.contains(500), l.contains(5000), "width \(w)")
            XCTAssertEqual(l.contains(200), l.contains(2000), "width \(w)")
        }
    }

    func testLabelsNeverOverlapAndStayInsideThePlot() {
        for w in stride(from: 40.0, through: 1200, by: 5) {
            let width = CGFloat(w)
            let s = spans(FrequencyAxis.labels(width: width), width: width).sorted { $0.lowerBound < $1.lowerBound }
            for (a, b) in zip(s, s.dropFirst()) {
                XCTAssertLessThanOrEqual(a.upperBound + FrequencyAxis.labelGap, b.lowerBound, "width \(w)")
            }
            // Only the decades may be centred near an edge; the edge labels themselves sit inside.
            XCTAssertEqual(FrequencyAxis.labelSpan(20, width: width).lowerBound, 0)
            XCTAssertEqual(FrequencyAxis.labelSpan(20_000, width: width).upperBound, width, accuracy: 1e-6)
        }
    }

    func testLabelAlignmentAtTheEdges() {
        XCTAssertEqual(FrequencyAxis.alignment(of: 20), .leading)
        XCTAssertEqual(FrequencyAxis.alignment(of: 20_000), .trailing)
        XCTAssertEqual(FrequencyAxis.alignment(of: 1000), .center)
    }

    // MARK: Mapping

    func testMappingRoundTripsFrequencyAndLevel() {
        let m = PlotMapping(rect: CGRect(x: 22, y: 10, width: 300, height: 120), dbRange: -20...20)
        XCTAssertEqual(m.x(20), 22, accuracy: 1e-9)
        XCTAssertEqual(m.x(20_000), 322, accuracy: 1e-9)
        XCTAssertEqual(m.x(632.455_5), 172, accuracy: 1e-3)   // geometric centre
        XCTAssertEqual(m.y(20), 10, accuracy: 1e-9)
        XCTAssertEqual(m.y(-20), 130, accuracy: 1e-9)
        XCTAssertEqual(m.y(0), 70, accuracy: 1e-9)
        for f in [20.0, 63, 1250, 19_999] { XCTAssertEqual(m.frequency(atX: m.x(f)), f, accuracy: f * 1e-9) }
        for d in [-20.0, -3.2, 0, 7.5] { XCTAssertEqual(m.db(atY: m.y(d)), d, accuracy: 1e-9) }
        XCTAssertTrue(m.contains(CGPoint(x: 100, y: 50)))
        XCTAssertFalse(m.contains(CGPoint(x: 10, y: 50)))
    }

    // MARK: Crosshair

    func testCurveValueInterpolatesInLogFrequency() {
        let pts = [PlotPoint(id: 0, frequency: 100, db: 0), PlotPoint(id: 1, frequency: 1000, db: 10),
                   PlotPoint(id: 2, frequency: 10_000, db: -10)]
        XCTAssertEqual(PlotCrosshair.value(of: pts, at: 100), 0)
        XCTAssertEqual(PlotCrosshair.value(of: pts, at: 1000), 10)
        XCTAssertEqual(PlotCrosshair.value(of: pts, at: 316.227_766)!, 5, accuracy: 1e-6)
        XCTAssertEqual(PlotCrosshair.value(of: pts, at: 3162.277_66)!, 0, accuracy: 1e-6)
        XCTAssertNil(PlotCrosshair.value(of: pts, at: 50))
        XCTAssertNil(PlotCrosshair.value(of: pts, at: 12_000))
        XCTAssertNil(PlotCrosshair.value(of: [], at: 1000))
    }

    func testReadoutText() {
        XCTAssertEqual(PlotCrosshair.frequencyText(63.2), "63 Hz")
        XCTAssertEqual(PlotCrosshair.frequencyText(20.4), "20 Hz")
        XCTAssertEqual(PlotCrosshair.frequencyText(251.3), "251 Hz")
        XCTAssertEqual(PlotCrosshair.frequencyText(1249.6), "1.25 kHz")
        XCTAssertEqual(PlotCrosshair.frequencyText(999.7), "1.00 kHz")
        XCTAssertEqual(PlotCrosshair.frequencyText(12_480), "12.5 kHz")
        XCTAssertEqual(PlotCrosshair.levelText(-3.24), "−3.2 dB")
        XCTAssertEqual(PlotCrosshair.levelText(1), "+1.0 dB")
        XCTAssertEqual(PlotCrosshair.levelText(-0.04), "0.0 dB")
    }

    func testReadoutFlipsAndStaysInsideThePlot() {
        let r = CGRect(x: 20, y: 0, width: 300, height: 120)
        let size = CGSize(width: 90, height: 36)
        func inside(_ o: CGPoint) -> Bool { r.insetBy(dx: 2.9, dy: 2.9).contains(CGRect(origin: o, size: size)) }
        // Middle: above and to the right.
        let mid = PlotCrosshair.readoutOrigin(cursor: CGPoint(x: 100, y: 80), size: size, in: r)
        XCTAssertEqual(mid, CGPoint(x: 108, y: 36))
        // Right edge: flips left of the cursor.
        let right = PlotCrosshair.readoutOrigin(cursor: CGPoint(x: 300, y: 80), size: size, in: r)
        XCTAssertEqual(right.x, 300 - 8 - 90)
        // Top edge: flips below the cursor.
        let top = PlotCrosshair.readoutOrigin(cursor: CGPoint(x: 100, y: 10), size: size, in: r)
        XCTAssertEqual(top.y, 18)
        // Everywhere: inside the plot.
        for x in stride(from: r.minX, through: r.maxX, by: 13) {
            for y in stride(from: r.minY, through: r.maxY, by: 9) {
                XCTAssertTrue(inside(PlotCrosshair.readoutOrigin(cursor: CGPoint(x: x, y: y), size: size, in: r)), "\(x), \(y)")
            }
        }
    }

    // MARK: Gutter

    func testLeadingGutterFitsTheWidestLabel() {
        for compact in [true, false] {
            let g = ResponsePlotView.leadingGutter(compact: compact)
            XCTAssertGreaterThanOrEqual(g, ChartChrome.axisLabelWidth("−30") + 2)
            XCTAssertLessThan(g, 30, "gutter as narrow as the labels allow")
        }
    }
}

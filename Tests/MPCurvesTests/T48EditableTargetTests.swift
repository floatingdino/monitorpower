import Foundation
import MPCore
import XCTest
@testable import MPCurves

/// T48: editable targets — interpolation through the nodes without overshoot, simplification tolerance, validation,
/// conversion to the fitter's tabulated curve, JSON compatibility and the CSV round trip.
final class T48EditableTargetTests: XCTestCase {
    private func nodes(_ pairs: [(Double, Double)]) -> [TargetNode] { pairs.map { TargetNode(frequency: $0.0, levelDB: $0.1) } }

    /// Deterministic pseudo-random node sets (sorted, inside the limits).
    private func randomTargets(count: Int) -> [EditableTarget] {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        return (0..<count).map { _ in
            let n = 2 + Int(next() * 10)
            var fs: [Double] = []
            while fs.count < n {
                let f = (20 * pow(1000, next()) * 10).rounded() / 10
                if fs.allSatisfy({ abs(log2($0 / f)) > 1.0 / 48 }) { fs.append(f) }
            }
            return EditableTarget(nodes: fs.sorted().map { TargetNode(frequency: $0, levelDB: (next() * 40 - 20) * (next() < 0.2 ? 0 : 1)) })
        }
    }

    // MARK: Interpolation

    func testCurvePassesThroughEveryNodeAndHoldsOutside() {
        for t in randomTargets(count: 50) {
            for n in t.nodes { XCTAssertEqual(t.level(at: n.frequency), n.levelDB, accuracy: 1e-9) }
            XCTAssertEqual(t.level(at: 5), t.nodes[0].levelDB, accuracy: 1e-12)
            XCTAssertEqual(t.level(at: 40_000), t.nodes.last!.levelDB, accuracy: 1e-12)
        }
    }

    func testNoOvershootBetweenNodes() {
        for t in randomTargets(count: 200) {
            for (a, b) in zip(t.nodes, t.nodes.dropFirst()) {
                let lo = min(a.levelDB, b.levelDB) - 1e-9, hi = max(a.levelDB, b.levelDB) + 1e-9
                var prev = a.levelDB
                for k in 1..<64 {
                    let f = a.frequency * pow(b.frequency / a.frequency, Double(k) / 64)
                    let v = t.level(at: f)
                    XCTAssertTrue(v >= lo && v <= hi, "overshoot \(v) between \(a) and \(b)")
                    // Monotone within the interval (follows the direction of the secant).
                    if b.levelDB >= a.levelDB { XCTAssertGreaterThanOrEqual(v, prev - 1e-9) } else { XCTAssertLessThanOrEqual(v, prev + 1e-9) }
                    prev = v
                }
            }
        }
    }

    func testSharpStepDoesNotRingAndFlatRunsStayFlat() {
        let t = EditableTarget(nodes: nodes([(20, 0), (100, 0), (120, 10), (1000, 10), (20_000, 10)]))
        for f in stride(from: 20.0, through: 100, by: 1) { XCTAssertEqual(t.level(at: f), 0, accuracy: 1e-12) }
        for f in stride(from: 120.0, through: 20_000, by: 37) { XCTAssertEqual(t.level(at: f), 10, accuracy: 1e-12) }
        // Smooth: continuous slope across a node (finite differences either side agree).
        let s = EditableTarget(nodes: nodes([(20, 0), (200, 3), (2000, 1), (20_000, -4)]))
        let e = 1e-6
        let left = (s.level(at: 200) - s.level(at: 200 * pow(2, -e))) / e
        let right = (s.level(at: 200 * pow(2, e)) - s.level(at: 200)) / e
        XCTAssertEqual(left, right, accuracy: 1e-3)
    }

    // MARK: Validation

    func testValidation() {
        XCTAssertTrue(EditableTarget.flat.isValid)
        XCTAssertEqual(EditableTarget(nodes: nodes([(100, 0)])).problems, [.tooFewNodes(count: 1)])
        XCTAssertEqual(EditableTarget(nodes: nodes([(10, 0), (1000, 0)])).problems, [.frequencyOutOfRange(node: 0, hz: 10)])
        XCTAssertEqual(EditableTarget(nodes: nodes([(20, 0), (25_000, 0)])).problems, [.frequencyOutOfRange(node: 1, hz: 25_000)])
        XCTAssertEqual(EditableTarget(nodes: nodes([(20, 21), (1000, 0)])).problems, [.levelOutOfRange(node: 0, db: 21)])
        XCTAssertEqual(EditableTarget(nodes: nodes([(20, 0), (1000, -20.5)])).problems, [.levelOutOfRange(node: 1, db: -20.5)])
        XCTAssertEqual(EditableTarget(nodes: nodes([(1000, 0), (100, 0)])).problems, [.notSorted(node: 1)])
        XCTAssertEqual(EditableTarget(nodes: nodes([(100, 0), (100, 3)])).problems, [.duplicateFrequency(node: 1, hz: 100)])
        XCTAssertEqual(EditableTarget(nodes: nodes([(20, .nan), (1000, 0)])).problems, [.nonFinite(node: 0)])
        XCTAssertTrue(EditableTarget(nodes: nodes([(20, -20), (20_000, 20)])).isValid, "limits are inclusive")
        var lim = EditableTarget.flat
        lim.correctionLimit = TargetCorrectionLimit(lowHz: 1000, highHz: 1050)
        XCTAssertEqual(lim.problems, [.invalidLimit(lowHz: 1000, highHz: 1050)])
        lim.correctionLimit = TargetCorrectionLimit(lowHz: 30, highHz: 16_000)
        XCTAssertTrue(lim.isValid)
        XCTAssertThrowsError(try EditableTarget(nodes: []).targetCurve(id: "x", displayName: "x"))
        XCTAssertNotNil(EditableTargetError.levelOutOfRange(node: 2, db: 25).errorDescription?.contains("Node 3"))
    }

    func testCorrectionLimitClampsTheFitBand() {
        let l = TargetCorrectionLimit(lowHz: 40, highHz: 12_000)
        XCTAssertEqual(l.clamp(20...20_000), 40...12_000)
        XCTAssertEqual(l.clamp(60...8000), 60...8000, "never widens")
        XCTAssertNil(l.clamp(13_000...20_000))
    }

    // MARK: From a target, simplification

    func testSimplifiedStaysWithinToleranceAndIsShort() throws {
        var targets = TargetCurve.builtIns.filter { if case .tabulated = $0.shape { return false }; return true }
        targets += TargetCurve.availableBuiltIns().targets.filter { if case .tabulated = $0.shape { return true }; return false }
        XCTAssertGreaterThanOrEqual(targets.count, 5)
        let check = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 12)
        for curve in targets {
            let full = EditableTarget(nodes: EditableTarget.resampled(curve))
            XCTAssertEqual(full.nodes.count, 31)
            let simple = EditableTarget(curve: curve)
            XCTAssertTrue(simple.isValid, curve.id)
            XCTAssertEqual(simple.nodes.first?.frequency ?? 0, 20, accuracy: 1e-9)
            XCTAssertEqual(simple.nodes.last?.frequency ?? 0, 20_000, accuracy: 1e-9)
            let err = zip(simple.levels(on: check), full.levels(on: check)).map { abs($0 - $1) }.max() ?? 0
            XCTAssertLessThanOrEqual(err, 0.25 + 1e-9, curve.id)
            XCTAssertLessThan(simple.nodes.count, 31, "\(curve.id) should simplify")
            if case .parametric = curve.shape {
                XCTAssertLessThanOrEqual(simple.maxDeviation(from: curve), 0.5, "\(curve.id) close to its source")
                XCTAssertLessThanOrEqual(simple.nodes.count, 12, curve.id)
            }
        }
        XCTAssertEqual(EditableTarget(curve: .flat).nodes.count, 2)
        // A tighter tolerance keeps more nodes.
        let h = TargetCurve.harmanInRoom
        XCTAssertGreaterThanOrEqual(EditableTarget(curve: h, tolerance: 0.05).nodes.count, EditableTarget(curve: h).nodes.count)
    }

    func testEditorTargetsReopenWithTheirOwnNodes() throws {
        var t = EditableTarget(nodes: nodes([(20, 3), (105, 4.5), (3000, -1), (20_000, -3)]))
        t.correctionLimit = TargetCorrectionLimit(lowHz: 30, highHz: 16_000)
        let c = try t.targetCurve(id: "user.abc", displayName: "Mine", sourceID: "room.harman-style", sourceName: "Harman")
        XCTAssertEqual(EditableTarget(curve: c), t)
        XCTAssertEqual(c.category, .custom)
        XCTAssertEqual(c.editorData?.sourceID, "room.harman-style")
        XCTAssertEqual(c.correctionLimit, t.correctionLimit)
    }

    // MARK: Conversion and JSON

    func testTabulatedCurveMatchesTheSmoothCurve() throws {
        for (k, t) in randomTargets(count: 30).enumerated() {
            XCTAssertTrue(t.isValid, "\(t.problems)")
            let c = try t.targetCurve(id: "t\(k)", displayName: "t")
            guard case .tabulated(let r) = c.shape else { return XCTFail("tabulated expected") }
            XCTAssertNil(r.phaseDeg)
            for n in t.nodes { XCTAssertEqual(c.level(at: n.frequency), n.levelDB, accuracy: 1e-9, "nodes are on the grid") }
            let probe = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 37)
            let diff = zip(c.response(on: probe).magnitudeDB, t.levels(on: probe)).map { abs($0 - $1) }.max() ?? 0
            XCTAssertLessThan(diff, 0.02, "fitter's curve ≈ editor curve")
        }
    }

    func testJSONRoundTripAndOlderFilesStayCompatible() throws {
        var t = EditableTarget(nodes: nodes([(20, 1), (500, -2), (20_000, 0)]))
        t.correctionLimit = TargetCorrectionLimit(lowHz: 25, highHz: 18_000)
        let c = try t.targetCurve(id: "user.x", displayName: "X")
        let back = try JSONDecoder().decode(TargetCurve.self, from: JSONEncoder().encode(c))
        XCTAssertEqual(back, c)
        let plain = try String(decoding: JSONEncoder().encode(TargetCurve.harmanInRoom), as: UTF8.self)
        XCTAssertFalse(plain.contains("editorData"))
        XCTAssertFalse(plain.contains("correctionLimit"))
        XCTAssertEqual(try JSONDecoder().decode(TargetCurve.self, from: Data(plain.utf8)), TargetCurve.harmanInRoom)
    }

    // MARK: CSV

    func testCSVRoundTripExactForTheEditorAndCloseForTheImport() throws {
        var t = EditableTarget(nodes: nodes([(20, 6.25), (63.7, 4), (1000, 0), (8000.5, -2.125), (20_000, -5)]))
        t.correctionLimit = TargetCorrectionLimit(lowHz: 32.5, highHz: 15_000)
        let csv = t.csv(name: "Desk target")
        XCTAssertTrue(csv.hasPrefix("# MonitorPower custom target: Desk target"))
        XCTAssertEqual(try EditableTarget.parse(csv), t, "editor reads its own nodes and limit back exactly")
        // The existing target import reads the same file (comments ignored) and reproduces the shape.
        let imported = try TargetCurve.parse(csv, id: "imp", displayName: "imp")
        let probe = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 24)
        let diff = zip(imported.response(on: probe).magnitudeDB, t.levels(on: probe)).map { abs($0 - $1) }.max() ?? 0
        XCTAssertLessThan(diff, 0.05)
        // Any plain table becomes an editable, simplified target.
        let plain = "frequency,dB\n20,4\n100,4\n1000,0\n10000,-2\n20000,-2\n"
        let p = try EditableTarget.parse(plain)
        XCTAssertTrue(p.isValid)
        XCTAssertNil(p.correctionLimit)
        XCTAssertEqual(p.level(at: 1000), 0, accuracy: 0.3)
        XCTAssertThrowsError(try EditableTarget.parse("no numbers here"))
    }
}

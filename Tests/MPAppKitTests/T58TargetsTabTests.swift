import Foundation
import MPCurves
import XCTest
@testable import MPAppKit

/// T58: the Targets tab's curve sampling, shared scale, tags and spoken descriptions.
final class T58TargetsTabTests: XCTestCase {
    func testFrequenciesAndPositions() {
        let f = TargetCurveSampler.frequencies(count: 61)
        XCTAssertEqual(f.first!, 20, accuracy: 1e-9)
        XCTAssertEqual(f.last!, 20_000, accuracy: 1e-6)
        XCTAssertEqual(f[30], 632.46, accuracy: 0.01, "log-spaced: the middle is the geometric mean")
        XCTAssertEqual(TargetCurveSampler.position(ofFrequency: 20), 0)
        XCTAssertEqual(TargetCurveSampler.position(ofFrequency: 20_000), 1, accuracy: 1e-12)
        XCTAssertEqual(TargetCurveSampler.position(ofFrequency: 5), 0, "clamped")
    }

    func testSharedRangeCoversAllBuiltIns() {
        let r = TargetCurveSampler.sharedRange(for: TargetCurve.builtIns)
        XCTAssertEqual(r, -18...12, "the X-curve and headphone targets fall furthest at 20 kHz; headphone peaks reach +11 dB")
        for t in TargetCurve.builtIns {
            for p in TargetCurveSampler.levels(of: t, count: 96) { XCTAssertTrue(r.contains(p.db), "\(t.id) at \(p.frequency)") }
        }
        XCTAssertEqual(TargetCurveSampler.sharedRange(for: [.flat]), -6...6)
        XCTAssertEqual(TargetCurveSampler.sharedRange(for: []), -6...6)
        XCTAssertEqual(TargetCurveSampler.levelTicks(-24...12), [-24, -18, -12, -6, 0, 6, 12])
        XCTAssertEqual(TargetCurveSampler.levelTicks(-30...24), [-24, -12, 0, 12, 24])
    }

    func testTags() {
        XCTAssertEqual(TargetCurveSampler.tags(for: .harmanInRoom, isBuiltIn: true, isEditorTarget: false, usedBy: 0), ["Speakers", "Approximation"])
        XCTAssertEqual(TargetCurveSampler.tags(for: .flat, isBuiltIn: true, isEditorTarget: false, usedBy: 2), ["Speakers", "Used by 2 profiles"])
        XCTAssertEqual(TargetCurveSampler.tags(for: .monitorPowerOverEar, isBuiltIn: true, isEditorTarget: false, usedBy: 1),
                       ["Headphones", "Used by 1 profile"])
        let custom = TargetCurve(id: "user.x", displayName: "Mine", category: .custom, description: "", attribution: "", shape: .flat)
        XCTAssertEqual(TargetCurveSampler.tags(for: custom, isBuiltIn: false, isEditorTarget: true, usedBy: 0), ["Custom"])
        XCTAssertEqual(TargetCurveSampler.tags(for: custom, isBuiltIn: false, isEditorTarget: false, usedBy: 0), ["Imported"])
    }

    func testSpokenSummaries() {
        XCTAssertEqual(TargetCurveSampler.summary(of: .flat), "Flat")
        XCTAssertEqual(TargetCurveSampler.summary(of: .harmanInRoom), "+8 dB at 20 Hz, −0.8 dB per octave above 1 kHz, relative to 1 kHz")
        XCTAssertEqual(TargetCurveSampler.summary(of: .bk1974), "−1.0 dB per octave above 1 kHz, relative to 1 kHz")
        let oe = TargetCurveSampler.summary(of: .monitorPowerOverEar)
        XCTAssertTrue(oe.contains("peak near 2.9 kHz"), oe)
        XCTAssertTrue(oe.contains("at 20 kHz"), oe)
        XCTAssertFalse(TargetCurveSampler.summary(of: .xCurve).contains("per octave"), "the X-curve has a knee, not a straight slope")
    }
}

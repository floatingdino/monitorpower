import Foundation
import MPCore
import MPFit
import MPProfile
import XCTest
@testable import mpcal

/// T51: `fit` reports spans its boost limits left short as `boost-limited` regions, and `verify --regions auto`
/// (which refits the profile) leaves them out of the verdict.
final class T51BoostLimitedCommandTests: MPCalTestCase {
    /// Flat from 20 Hz with a broad 10 dB dip at 100 Hz (Q 1): more than the room preset's +3 dB per filter and
    /// +6 dB total can lift.
    func writeDip(_ name: String = "dip.json") throws -> String {
        let g = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 48)
        let c = FilterCascade.response(filters: [PEQFilter(kind: .peaking, frequency: 100, gainDB: -10, q: 1)], frequencies: g, sampleRate: 48_000)
        let doc = MeasurementDocument(source: "synthetic", response: FrequencyResponse(frequencies: g, magnitudeDB: c.magnitudeDB.map { $0 + 80 }))
        let p = path(name)
        try doc.write(to: URL(fileURLWithPath: p))
        return p
    }

    func testFitJSONAndTextReportBoostLimitedRegions() throws {
        let m = try writeDip()
        let r = mpcal(["fit", "--measurement", m, "--target", "flat", "--preset", "room", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        let obj = try r.json()
        let regions = try XCTUnwrap(obj["regions"] as? [[String: Any]])
        let limited = try XCTUnwrap(regions.first { $0["reason"] as? String == "boost-limited" }, "\(regions)")
        XCTAssertTrue(["max-boost", "total-boost"].contains(limited["boostLimit"] as? String ?? ""), "\(limited)")
        XCTAssertGreaterThan(limited["shortfallDB"] as? Double ?? 0, 1)
        XCTAssertGreaterThan(limited["appliedBoostDB"] as? Double ?? 0, 0.5)
        XCTAssertNotNil(limited["boostLimitDB"] as? Double)
        let lo = try XCTUnwrap(limited["lowHz"] as? Double), hi = try XCTUnwrap(limited["highHz"] as? Double)
        XCTAssertTrue(lo < 100 && hi > 100, "\(lo)–\(hi)")
        // Regions other than boost-limited carry no new keys.
        XCTAssertTrue(regions.filter { $0["reason"] as? String != "boost-limited" }.allSatisfy { $0["boostLimit"] == nil })
        let text = try XCTUnwrap((obj["summary"] as? [String: Any])?["text"] as? String)
        XCTAssertTrue(text.contains("short (more boost than the"), text)

        let t = mpcal(["fit", "--measurement", m, "--target", "flat", "--preset", "room"])
        XCTAssertEqual(t.code, 0, t.err)
        XCTAssertTrue(t.out.contains("[boost-limited]"), t.out)
    }

    func testVerifyAutoLeavesTheShortfallOut() throws {
        let m = try writeDip()
        XCTAssertEqual(mpcal(["fit", "--measurement", m, "--target", "flat", "--preset", "room", "--save-profile", "--name", "Dip"]).code, 0)
        let plain = mpcal(["verify", "--measurement", m, "--target", "flat", "--profile", "Dip", "--regions", "none", "--json"])
        XCTAssertEqual(plain.code, MPCalExit.verificationFailed, "without regions the unfilled dip fails: \(plain.out)")

        let auto = mpcal(["verify", "--measurement", m, "--target", "flat", "--profile", "Dip", "--json"])
        XCTAssertEqual(auto.code, 0, auto.out + auto.err)
        let h = try auto.json()
        XCTAssertEqual(h["pass"] as? Bool, true)
        let reasons = (h["regions"] as? [[String: Any]] ?? []).compactMap { $0["reason"] as? String }
        XCTAssertTrue(reasons.contains("boost-limited"), "\(reasons)")
        // Detection on the measurement alone cannot know them.
        let room = try mpcal(["verify", "--measurement", m, "--target", "flat", "--profile", "Dip", "--regions", "room", "--json"]).json()
        XCTAssertFalse((room["regions"] as? [[String: Any]] ?? []).contains { $0["reason"] as? String == "boost-limited" })

        let text = mpcal(["verify", "--measurement", m, "--target", "flat", "--profile", "Dip"])
        XCTAssertEqual(text.code, 0, text.out)
        XCTAssertTrue(text.out.contains("[boost-limited]"), text.out)
        print("[T51] verify: \(text.out)")
    }
}

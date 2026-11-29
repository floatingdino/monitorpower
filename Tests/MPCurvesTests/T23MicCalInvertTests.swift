import Foundation
import MPCore
import XCTest
@testable import MPCurves

/// T23: mic-calibration invert option (files that store the correction instead of the response).
final class T23MicCalInvertTests: XCTestCase {
    private let text = "*1000Hz\t-39.3\n20\t-2.0\n1000\t0.0\n8000\t3.0\n20000\t1.0\n"

    func testDefaultSubtractsAndInvertAdds() throws {
        let cal = try MicCalibration.parse(text, fileName: "123-4567.txt")
        XCTAssertFalse(cal.inverted)
        let grid = [20.0, 1000, 8000]
        let flat = FrequencyResponse(frequencies: grid, magnitudeDB: [0, 0, 0])
        XCTAssertEqual(cal.apply(to: flat).magnitudeDB, [2, 0, -3])
        let inv = cal.withInversion(true)
        XCTAssertTrue(inv.inverted)
        XCTAssertEqual(inv.apply(to: flat).magnitudeDB, [-2, 0, 3])
        XCTAssertEqual(cal.correction(at: 8000), -3, accuracy: 1e-9)
        XCTAssertEqual(inv.correction(at: 8000), 3, accuracy: 1e-9)
        XCTAssertEqual(inv.deviation(at: 8000), 3, accuracy: 1e-9, "deviation stays the file's value")
    }

    func testInvertedPhaseIsAddedToo() {
        let r = FrequencyResponse(frequencies: [100, 1000], magnitudeDB: [1, 1], phaseDeg: [10, 10])
        let cal = MicCalibration(response: r, inverted: true)
        let m = FrequencyResponse(frequencies: [100, 1000], magnitudeDB: [0, 0], phaseDeg: [0, 0])
        XCTAssertEqual(cal.apply(to: m).phaseDeg, [10, 10])
        XCTAssertEqual(cal.withInversion(false).apply(to: m).phaseDeg, [-10, -10])
    }

    func testCodableRoundTripAndPreT23Decoding() throws {
        let cal = try MicCalibration.parse(text).withInversion(true)
        let data = try JSONEncoder().encode(cal)
        XCTAssertEqual(try JSONDecoder().decode(MicCalibration.self, from: data), cal)
        // A file written before T23 has no "inverted" key.
        var obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        obj.removeValue(forKey: "inverted")
        let old = try JSONDecoder().decode(MicCalibration.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertFalse(old.inverted)
        XCTAssertEqual(old.response, cal.response)
    }
}

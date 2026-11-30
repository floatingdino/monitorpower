import Foundation
import MPCore
import XCTest
@testable import MPProfile

/// T34: per-position responses in `MeasurementSnapshot` are additive and Codable-compatible.
final class T34SnapshotPositionsTests: XCTestCase {
    private let r = FrequencyResponse(frequencies: [20, 100, 1000, 10_000], magnitudeDB: [3, 1, 0, -2])

    func testPreT34ProfileJSONStillDecodes() throws {
        let json = """
        {"schemaVersion": 1, "id": "6F9619FF-8B86-D011-B42D-00C04FC964FF", "name": "Old desk",
         "measurements": [{"id": "7F9619FF-8B86-D011-B42D-00C04FC964FF", "label": "3-position average",
                           "date": "2026-11-01T10:00:00.000Z",
                           "raw": {"frequencies": [20, 100, 1000, 10000], "magnitudeDB": [3, 1, 0, -2]}}]}
        """
        let p = try ProfileJSON.decoder().decode(Profile.self, from: Data(json.utf8))
        XCTAssertEqual(p.measurements.count, 1)
        XCTAssertNil(p.measurements[0].positions)
        XCTAssertEqual(p.measurements[0].raw, r)
        // Re-saving an old profile doesn't invent the key.
        let text = String(decoding: try ProfileJSON.encoder().encode(p), as: UTF8.self)
        XCTAssertFalse(text.contains("\"positions\""), text)
    }

    func testPositionsRoundTrip() throws {
        let a = FrequencyResponse(frequencies: r.frequencies, magnitudeDB: [6, 1, 0, -2])
        let b = FrequencyResponse(frequencies: r.frequencies, magnitudeDB: [0, 1, 0, -2])
        let snap = MeasurementSnapshot(label: "2-position average", raw: r,
                                       positions: [.init(spot: 1, label: "Position 1 (centre)", raw: a),
                                                   .init(spot: 2, label: "Position 2 (left)", raw: b)])
        let p = Profile(name: "Desk", measurements: [snap])
        let back = try ProfileJSON.decoder().decode(Profile.self, from: ProfileJSON.encoder().encode(p))
        XCTAssertEqual(back.measurements, p.measurements)
        XCTAssertEqual(back.measurements[0].positions?.map(\.spot), [1, 2])
        XCTAssertTrue(back.unknownFields.isEmpty)
    }

    func testInconsistentPositionCurveIsRejected() {
        let json = """
        {"id": "6F9619FF-8B86-D011-B42D-00C04FC964FF", "name": "X",
         "measurements": [{"id": "7F9619FF-8B86-D011-B42D-00C04FC964FF", "label": "", "date": "2026-11-01T10:00:00.000Z",
                           "raw": {"frequencies": [20, 100], "magnitudeDB": [0, 0]},
                           "positions": [{"spot": 1, "label": "", "raw": {"frequencies": [20, 100], "magnitudeDB": [0]}}]}]}
        """
        XCTAssertThrowsError(try ProfileJSON.decoder().decode(Profile.self, from: Data(json.utf8)))
    }
}

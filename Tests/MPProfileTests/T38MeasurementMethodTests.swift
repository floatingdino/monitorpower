import Foundation
import MPCore
import XCTest
@testable import MPProfile

/// T38: the stored measurement records how it was measured; absent for older files.
final class T38MeasurementMethodTests: XCTestCase {
    func testMethodRoundTripsAndIsOptional() throws {
        let r = FrequencyResponse(frequencies: [20, 1000, 20000], magnitudeDB: [0, 0, 0])
        let snap = MeasurementSnapshot(label: "Moving-mic average (25 s)", raw: r, method: .movingMic)
        let data = try JSONEncoder().encode(snap)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("\"method\":\"movingMic\""))
        XCTAssertEqual(try JSONDecoder().decode(MeasurementSnapshot.self, from: data).method, .movingMic)
        let old = try JSONEncoder().encode(MeasurementSnapshot(raw: r))
        XCTAssertFalse(String(decoding: old, as: UTF8.self).contains("method"), "absent when nil")
        XCTAssertNil(try JSONDecoder().decode(MeasurementSnapshot.self, from: old).method)
        // A value from a newer build decodes as is.
        let future = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "movingMic", with: "chirp")
        XCTAssertEqual(try JSONDecoder().decode(MeasurementSnapshot.self, from: Data(future.utf8)).method?.rawValue, "chirp")
    }
}

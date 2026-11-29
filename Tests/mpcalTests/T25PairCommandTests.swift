import Foundation
import MPProfile
import XCTest
@testable import mpcal

/// T25: `--pair` on the assignment commands.
final class T25PairCommandTests: MPCalTestCase {
    private func importEQ(_ name: String, gain: Double = -4) throws {
        let eq = path("\(UUID().uuidString).txt")
        try "Preamp: -2 dB\nFilter 1: ON PK Fc 1000 Hz Gain \(gain) dB Q 1.5\n".write(toFile: eq, atomically: true, encoding: .utf8)
        let r = mpcal(["profile", "import", eq, "--name", name])
        XCTAssertEqual(r.code, 0, r.err)
    }

    func testAssignResolveUnassignPerPair() throws {
        try importEQ("Monitors")
        try importEQ("Phones", gain: 3)
        XCTAssertEqual(mpcal(["profile", "assign", "Monitors", "--device", "Fake Speakers USB"]).code, 0)
        let a = mpcal(["profile", "assign", "Phones", "--device", "Fake Speakers USB", "--pair", "2,3", "--json"])
        XCTAssertEqual(a.code, 0, a.err)
        let table = ProfileStore(directory: store).loadAssignments().table
        XCTAssertEqual(table.assignments.count, 2)
        XCTAssertEqual(table.assignments.last?.match.pair, ChannelPair(2, 3))
        XCTAssertNil(table.assignments.first?.match.pair)

        var r = try mpcal(["profile", "resolve", "--device", "Fake Speakers USB", "--pair", "2,3", "--json"]).json()
        XCTAssertEqual(r["profileName"] as? String, "Phones")
        XCTAssertEqual(r["active"] as? Bool, true)
        XCTAssertEqual(r["pair"] as? [Int], [2, 3])
        r = try mpcal(["profile", "resolve", "--device", "Fake Speakers USB", "--json"]).json()
        XCTAssertEqual(r["profileName"] as? String, "Monitors")
        XCTAssertNil(r["pair"])

        XCTAssertEqual(mpcal(["profile", "bypass", "on", "--match-uid", "fake-usb-uid", "--pair", "2,3"]).code, 0)
        r = try mpcal(["profile", "resolve", "--match-uid", "fake-usb-uid", "--pair", "2-3", "--json"]).json()
        XCTAssertEqual(r["bypassed"] as? Bool, true)
        r = try mpcal(["profile", "resolve", "--match-uid", "fake-usb-uid", "--json"]).json()
        XCTAssertEqual(r["bypassed"] as? Bool, false, "bypass is per pair")

        XCTAssertEqual(mpcal(["profile", "unassign", "--match-uid", "fake-usb-uid", "--pair", "2,3"]).code, 0)
        r = try mpcal(["profile", "resolve", "--match-uid", "fake-usb-uid", "--pair", "2,3", "--json"]).json()
        XCTAssertEqual(r["active"] as? Bool, false)
        XCTAssertNil(r["profileID"])
        XCTAssertTrue(mpcal(["profile", "resolve", "--match-uid", "fake-usb-uid", "--pair", "2,3"]).out.contains("not rendered"))
        XCTAssertEqual(ProfileStore(directory: store).loadAssignments().table.assignments.count, 1)

        let list = try mpcal(["profile", "assign", "Phones", "--match-name", "Fake Speakers USB", "--pair", "2,3", "--json"]).json()
        XCTAssertNotNil(list["assignments"])
    }

    func testPairIsValidated() throws {
        try importEQ("Phones")
        XCTAssertEqual(mpcal(["profile", "assign", "Phones", "--device", "Fake Speakers USB", "--pair", "4,5"]).code,
                       MPCalExit.usage, "4-output device has no channels 4/5")
        XCTAssertEqual(mpcal(["profile", "assign", "Phones", "--device", "Fake Speakers USB", "--pair", "3"]).code, MPCalExit.usage)
        XCTAssertEqual(mpcal(["profile", "assign", "Phones", "--device", "Fake Speakers USB", "--pair", "2,2"]).code, MPCalExit.usage)
        XCTAssertEqual(mpcal(["profile", "bypass", "on", "--pair", "2,3"]).code, MPCalExit.usage, "--pair needs an output")
        XCTAssertTrue(ProfileStore(directory: store).loadAssignments().table.assignments.isEmpty)
    }
}

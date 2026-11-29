import XCTest
@testable import MPProfile

final class AssignmentTests: XCTestCase {
    let builtin = "BuiltInSpeakerDevice"
    let pSpeakers = UUID(), pPhones = UUID(), pScarlett = UUID(), pByName = UUID(), pDefault = UUID()

    func table() -> AssignmentTable {
        AssignmentTable(assignments: [
            ProfileAssignment(match: .name("Scarlett 2i4 USB"), profileID: pByName),
            ProfileAssignment(match: .uid(builtin), profileID: pSpeakers),
            ProfileAssignment(match: .uid(builtin, dataSource: "Headphones"), profileID: pPhones),
            ProfileAssignment(match: .uid("AppleUSBAudioEngine:Focusrite:Scarlett:1"), profileID: pScarlett),
        ], defaultProfileID: pDefault)
    }

    func testDataSourceQualifierBeatsPlainUID() {
        let t = table()
        XCTAssertEqual(t.resolveProfileID(uid: builtin, name: "MacBook Pro Speakers", dataSource: "Headphones"), pPhones)
        XCTAssertEqual(t.resolveProfileID(uid: builtin, name: "MacBook Pro Speakers", dataSource: "headphones"), pPhones,
                       "data source compare is case-insensitive")
        XCTAssertEqual(t.resolveProfileID(uid: builtin, name: "MacBook Pro Speakers", dataSource: "Internal Speakers"), pSpeakers)
        XCTAssertEqual(t.resolveProfileID(uid: builtin, name: nil, dataSource: nil), pSpeakers)
    }

    func testUIDBeatsName() {
        let t = table()
        let r = t.resolve(uid: "AppleUSBAudioEngine:Focusrite:Scarlett:1", name: "Scarlett 2i4 USB", dataSource: nil)
        XCTAssertEqual(r.profileID, pScarlett)
        XCTAssertEqual(r.reason, .rule(.uid))
    }

    func testNameFallbackWhenUIDUnknown() {
        let t = table()
        let r = t.resolve(uid: "AppleUSBAudioEngine:Focusrite:Scarlett:2", name: "  scarlett 2i4 usb ", dataSource: nil)
        XCTAssertEqual(r.profileID, pByName)
        XCTAssertEqual(r.reason, .rule(.name))
    }

    func testNameWithDataSourceBeatsName() {
        var t = table()
        let q = UUID()
        t.assign(q, to: .name("Scarlett 2i4 USB", dataSource: "Line 3/4"))
        XCTAssertEqual(t.resolveProfileID(uid: "x", name: "Scarlett 2i4 USB", dataSource: "Line 3/4"), q)
        XCTAssertEqual(t.resolveProfileID(uid: "x", name: "Scarlett 2i4 USB", dataSource: nil), pByName)
    }

    func testGlobalDefaultAndNoDefault() {
        var t = table()
        let r = t.resolve(uid: "HDMI", name: "LG TV", dataSource: nil)
        XCTAssertEqual(r.profileID, pDefault)
        XCTAssertEqual(r.reason, .globalDefault)
        t.defaultProfileID = nil
        XCTAssertNil(t.resolveProfileID(uid: "HDMI", name: "LG TV", dataSource: nil))
        XCTAssertEqual(t.resolve(uid: "HDMI", name: "LG TV", dataSource: nil).reason, .noMatch)
    }

    func testExplicitNoneSuppressesDefault() {
        var t = table()
        t.assign(nil, to: .uid("HDMI"))
        let r = t.resolve(uid: "HDMI", name: "LG TV", dataSource: nil)
        XCTAssertNil(r.profileID)
        XCTAssertFalse(r.bypassed)
        XCTAssertEqual(r.reason, .rule(.uid))
    }

    func testPerDeviceBypassKeepsBinding() {
        var t = table()
        t.setBypassed(true, for: .uid(builtin, dataSource: "Headphones"))
        XCTAssertTrue(t.isBypassed(uid: builtin, name: nil, dataSource: "Headphones"))
        XCTAssertNil(t.resolveProfileID(uid: builtin, name: nil, dataSource: "Headphones"))
        XCTAssertFalse(t.isBypassed(uid: builtin, name: nil, dataSource: "Internal Speakers"),
                       "bypass is scoped to the qualified rule")
        t.setBypassed(false, for: .uid(builtin, dataSource: "Headphones"))
        XCTAssertEqual(t.resolveProfileID(uid: builtin, name: nil, dataSource: "Headphones"), pPhones)
    }

    func testBypassOnUnassignedDeviceAndGlobalBypass() {
        var t = table()
        t.setBypassed(true, for: .uid("HDMI"))
        XCTAssertTrue(t.isBypassed(uid: "HDMI", name: nil, dataSource: nil))
        t.globalBypass = true
        let r = t.resolve(uid: builtin, name: nil, dataSource: nil)
        XCTAssertTrue(r.bypassed); XCTAssertNil(r.profileID); XCTAssertEqual(r.reason, .globalBypass)
    }

    func testAssignReplacesSameTarget() {
        var t = table()
        let n = UUID()
        t.assign(n, to: .uid(builtin))
        XCTAssertEqual(t.assignments.filter { $0.match.deviceUID == builtin }.count, 2, "qualified rule is separate")
        XCTAssertEqual(t.resolveProfileID(uid: builtin, name: nil, dataSource: nil), n)
    }

    func testRemoveReferences() {
        var t = table()
        t.setBypassed(true, for: .uid(builtin))
        t.removeReferences(to: pSpeakers)
        // Bypassed rule kept with no profile; default untouched.
        XCTAssertTrue(t.isBypassed(uid: builtin, name: nil, dataSource: nil))
        t.removeReferences(to: pDefault)
        XCTAssertNil(t.defaultProfileID)
        t.removeReferences(to: pScarlett)
        XCTAssertFalse(t.assignments.contains { $0.profileID == pScarlett })
    }

    func testTieBreakIsFirstRule() {
        let a = UUID(), b = UUID()
        let t = AssignmentTable(assignments: [ProfileAssignment(match: .uid("X"), profileID: a),
                                              ProfileAssignment(match: .uid("X"), profileID: b)])
        XCTAssertEqual(t.resolveProfileID(uid: "X", name: nil, dataSource: nil), a)
    }

    func testRuleWithUIDDoesNotMatchByName() {
        let t = AssignmentTable(assignments: [ProfileAssignment(match: DeviceMatch(deviceUID: "A", deviceName: "Speakers"), profileID: UUID())])
        XCTAssertNil(t.resolveProfileID(uid: "B", name: "Speakers", dataSource: nil))
    }

    func testCodableRoundTripAndTolerance() throws {
        var t = table()
        t.setBypassed(true, for: .uid("HDMI"))
        let back = try ProfileJSON.decoder().decode(AssignmentTable.self, from: ProfileJSON.encoder().encode(t))
        XCTAssertEqual(back, t)
        let minimal = try ProfileJSON.decoder().decode(AssignmentTable.self, from: Data(#"{"schemaVersion": 3, "future": 1}"#.utf8))
        XCTAssertEqual(minimal.assignments, [])
        XCTAssertFalse(minimal.globalBypass)
    }
}

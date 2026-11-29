import XCTest
@testable import MPProfile

/// T25: assignments keyed by device + channel pair, and migration of schema-1 files.
final class T25PairAssignmentTests: XCTestCase {
    let scarlett = "AppleUSBAudioEngine:Focusrite:Scarlett 18i8"
    let pMonitors = UUID(), pPhones = UUID(), pDefault = UUID(), pByName = UUID()

    // MARK: ChannelPair

    func testChannelPairCodecParseAndValidation() throws {
        let p = ChannelPair(2, 3)
        XCTAssertEqual(String(data: try JSONEncoder().encode(p), encoding: .utf8), "[2,3]")
        XCTAssertEqual(try JSONDecoder().decode(ChannelPair.self, from: Data("[2,3]".utf8)), p)
        XCTAssertThrowsError(try JSONDecoder().decode(ChannelPair.self, from: Data("[1,1]".utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(ChannelPair.self, from: Data("[-1,0]".utf8)))
        XCTAssertEqual(ChannelPair.parse("2,3"), p)
        XCTAssertEqual(ChannelPair.parse(" 2 - 3 "), p)
        XCTAssertNil(ChannelPair.parse("3"))
        XCTAssertNil(ChannelPair.parse("2,2"))
        XCTAssertNil(ChannelPair.parse("a,b"))
        XCTAssertEqual(p.displayName, "3–4")
        XCTAssertEqual(p.description, "2,3")
        XCTAssertTrue(p.fits(outputChannels: 4))
        XCTAssertFalse(p.fits(outputChannels: 3))
        XCTAssertEqual(ChannelPair.pairs(outputChannels: 5), [ChannelPair(0, 1), ChannelPair(2, 3)])
        XCTAssertEqual(ChannelPair.pairs(outputChannels: 1), [])
    }

    // MARK: Migration

    /// A file written before T25 (schema 1, no pairs, no `enabled`) decodes unchanged and every rule means the
    /// device's default pair; re-encoding writes schema 2 without adding pair / enabled keys.
    func testSchema1FileMigratesToDefaultPairRules() throws {
        let json = """
        {"schemaVersion": 1, "globalBypass": false, "defaultProfileID": "\(pDefault.uuidString)",
         "assignments": [
           {"match": {"deviceUID": "\(scarlett)", "deviceName": "Scarlett 18i8"}, "profileID": "\(pMonitors.uuidString)", "bypassed": false},
           {"match": {"deviceName": "TV"}, "bypassed": true}
         ]}
        """
        let t = try ProfileJSON.decoder().decode(AssignmentTable.self, from: Data(json.utf8))
        XCTAssertEqual(t.schemaVersion, 1)
        XCTAssertEqual(t.assignments.count, 2)
        XCTAssertNil(t.assignments[0].match.pair)
        XCTAssertTrue(t.assignments[0].enabled)
        // Old API and the pair API agree on the default pair.
        XCTAssertEqual(t.resolveProfileID(uid: scarlett, name: "Scarlett 18i8", dataSource: nil), pMonitors)
        let r = t.resolve(uid: scarlett, name: nil, dataSource: nil, pair: nil, defaultPair: .front)
        XCTAssertEqual(r.profileID, pMonitors)
        XCTAssertTrue(r.active)
        XCTAssertEqual(t.resolve(uid: scarlett, name: nil, dataSource: nil, pair: .front, defaultPair: .front).profileID, pMonitors)
        // Another pair of the same device is not touched by a pair-less rule nor the default profile.
        let other = t.resolve(uid: scarlett, name: nil, dataSource: nil, pair: ChannelPair(2, 3), defaultPair: .front)
        XCTAssertEqual(other.reason, .noMatch)
        XCTAssertNil(other.profileID)
        XCTAssertFalse(other.active)
        XCTAssertEqual(other.pair, ChannelPair(2, 3))
        XCTAssertEqual(t.additionalPairs(uid: scarlett, name: nil, dataSource: nil, defaultPair: .front), [])

        let data = try ProfileJSON.encoder().encode(t)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("\"pair\""), text)
        XCTAssertFalse(text.contains("\"enabled\""), text)
        let obj = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(obj["schemaVersion"] as? Int, AssignmentTable.currentSchemaVersion)
        XCTAssertEqual(AssignmentTable.currentSchemaVersion, 2)
        var back = try ProfileJSON.decoder().decode(AssignmentTable.self, from: data)
        back.schemaVersion = t.schemaVersion
        XCTAssertEqual(back, t)
    }

    func testPairRuleRoundTripsWithEnabledFlag() throws {
        var t = AssignmentTable()
        t.assign(pPhones, to: .uid(scarlett, pair: ChannelPair(2, 3)))
        t.setEnabled(false, for: .uid(scarlett, pair: ChannelPair(2, 3)))
        let data = try ProfileJSON.encoder().encode(t)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("\"enabled\" : false") || text.contains("\"enabled\":false"), text)
        let back = try ProfileJSON.decoder().decode(AssignmentTable.self, from: data)
        XCTAssertEqual(back, t)
        XCTAssertEqual(back.assignments[0].match.pair, ChannelPair(2, 3))
        XCTAssertFalse(back.assignments[0].enabled)
        // A pair in a hand-written file is a 0-based array.
        let hand = """
        {"schemaVersion": 2, "assignments": [{"match": {"deviceUID": "x", "pair": [4, 5]}, "profileID": "\(pPhones.uuidString)"}]}
        """
        let h = try ProfileJSON.decoder().decode(AssignmentTable.self, from: Data(hand.utf8))
        XCTAssertEqual(h.assignments[0].match.pair, ChannelPair(4, 5))
        XCTAssertTrue(h.assignments[0].enabled)
    }

    // MARK: Resolution per pair

    func testEachPairResolvesItsOwnRule() {
        var t = AssignmentTable(defaultProfileID: pDefault)
        t.assign(pMonitors, to: .uid(scarlett))
        t.assign(pPhones, to: .uid(scarlett, pair: ChannelPair(2, 3)))
        t.assign(pByName, to: .name("Scarlett 18i8", pair: ChannelPair(4, 5)))
        t.setEnabled(false, for: .name("Scarlett 18i8", pair: ChannelPair(4, 5)))

        XCTAssertEqual(t.resolve(uid: scarlett, name: "Scarlett 18i8", dataSource: nil, pair: nil, defaultPair: .front).profileID, pMonitors)
        let phones = t.resolve(uid: scarlett, name: "Scarlett 18i8", dataSource: nil, pair: ChannelPair(2, 3), defaultPair: .front)
        XCTAssertEqual(phones.profileID, pPhones)
        XCTAssertEqual(phones.reason, .rule(.uid))
        XCTAssertTrue(phones.active)
        let off = t.resolve(uid: scarlett, name: "Scarlett 18i8", dataSource: nil, pair: ChannelPair(4, 5), defaultPair: .front)
        XCTAssertEqual(off.profileID, pByName, "disabled pairs keep their profile choice")
        XCTAssertFalse(off.active)
        XCTAssertEqual(t.additionalPairs(uid: scarlett, name: "Scarlett 18i8", dataSource: nil, defaultPair: .front),
                       [ChannelPair(2, 3), ChannelPair(4, 5)])
        // A different device sees none of these pairs; its default pair gets the default profile.
        XCTAssertEqual(t.additionalPairs(uid: "other", name: "Other", dataSource: nil, defaultPair: .front), [])
        XCTAssertEqual(t.resolve(uid: "other", name: "Other", dataSource: nil, pair: nil, defaultPair: .front).profileID, pDefault)
        // Re-enabling restores it.
        t.setEnabled(true, for: .name("Scarlett 18i8", pair: ChannelPair(4, 5)))
        XCTAssertTrue(t.resolve(uid: scarlett, name: "Scarlett 18i8", dataSource: nil, pair: ChannelPair(4, 5), defaultPair: .front).active)
    }

    func testExplicitDefaultPairBeatsPairlessRuleAtSameSpecificity() {
        var t = AssignmentTable()
        t.assign(pMonitors, to: .uid(scarlett))
        t.assign(pPhones, to: .uid(scarlett, pair: ChannelPair(0, 1)))
        t.assign(pByName, to: .name("Scarlett", pair: ChannelPair(0, 1)))
        XCTAssertEqual(t.assignments.count, 3, "pair is part of the rule key")
        XCTAssertEqual(t.resolve(uid: scarlett, name: "Scarlett", dataSource: nil, pair: nil, defaultPair: .front).profileID, pPhones)
        XCTAssertEqual(t.resolveProfileID(uid: scarlett, name: "Scarlett", dataSource: nil), pPhones)
        // UID beats name even when the name rule names the pair.
        var u = AssignmentTable()
        u.assign(pMonitors, to: .uid(scarlett))
        u.assign(pByName, to: .name("Scarlett", pair: ChannelPair(0, 1)))
        XCTAssertEqual(u.resolve(uid: scarlett, name: "Scarlett", dataSource: nil, pair: nil, defaultPair: .front).profileID, pMonitors)
        // With an unknown default pair only pair-less rules address it.
        XCTAssertEqual(t.resolve(uid: scarlett, name: "Scarlett", dataSource: nil, pair: nil, defaultPair: nil).profileID, pMonitors)
        // A device whose default pair is 2–3: the 0–1 rules are an additional pair there.
        let r = t.resolve(uid: scarlett, name: "Scarlett", dataSource: nil, pair: nil, defaultPair: ChannelPair(2, 3))
        XCTAssertEqual(r.profileID, pMonitors)
        XCTAssertEqual(t.additionalPairs(uid: scarlett, name: "Scarlett", dataSource: nil, defaultPair: ChannelPair(2, 3)), [ChannelPair(0, 1)])
    }

    func testGlobalBypassAndRemovalPerPair() {
        var t = AssignmentTable()
        t.assign(pMonitors, to: .uid(scarlett))
        t.assign(pPhones, to: .uid(scarlett, pair: ChannelPair(2, 3)))
        t.setBypassed(true, for: .uid(scarlett, pair: ChannelPair(2, 3)))
        let b = t.resolve(uid: scarlett, name: nil, dataSource: nil, pair: ChannelPair(2, 3), defaultPair: .front)
        XCTAssertTrue(b.bypassed)
        XCTAssertNil(b.profileID)
        XCTAssertTrue(b.active)
        XCTAssertFalse(t.resolve(uid: scarlett, name: nil, dataSource: nil, pair: nil, defaultPair: .front).bypassed)
        t.globalBypass = true
        let g = t.resolve(uid: scarlett, name: nil, dataSource: nil, pair: ChannelPair(2, 3), defaultPair: .front)
        XCTAssertEqual(g.reason, .globalBypass)
        XCTAssertTrue(g.active, "global bypass keeps the pair playing (uncorrected)")
        t.globalBypass = false
        // Deleting the profile keeps the bypassed pair rule (and its enabled state).
        t.setEnabled(false, for: .uid(scarlett, pair: ChannelPair(2, 3)))
        t.removeReferences(to: pPhones)
        XCTAssertEqual(t.assignments.count, 2)
        XCTAssertFalse(t.assignments[1].enabled)
        t.removeAssignment(for: .uid(scarlett, pair: ChannelPair(2, 3)))
        XCTAssertEqual(t.assignments.count, 1, "removing a pair rule leaves the device's default-pair rule")
        XCTAssertNil(t.assignments[0].match.pair)
        // Enabling a pair without a rule creates one with no profile (flat).
        t.setEnabled(true, for: .uid(scarlett, pair: ChannelPair(4, 5)))
        let flat = t.resolve(uid: scarlett, name: nil, dataSource: nil, pair: ChannelPair(4, 5), defaultPair: .front)
        XCTAssertTrue(flat.active)
        XCTAssertNil(flat.profileID)
        // Disabling a pair that has no rule does nothing.
        t.setEnabled(false, for: .uid(scarlett, pair: ChannelPair(6, 7)))
        XCTAssertEqual(t.assignments.count, 2)
    }

    func testPairlessMatchAPIIgnoresPairRules() {
        XCTAssertNil(DeviceMatch.uid("x", pair: ChannelPair(2, 3)).match(uid: "x", name: nil, dataSource: nil))
        XCTAssertEqual(DeviceMatch.uid("x").match(uid: "x", name: nil, dataSource: nil), .uid)
        XCTAssertEqual(DeviceMatch.uid("x").with(pair: ChannelPair(2, 3)).pair, ChannelPair(2, 3))
    }
}

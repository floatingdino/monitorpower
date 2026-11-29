import XCTest
import MPCore
@testable import MPProfile

final class ProfileModelTests: XCTestCase {
    func roundTrip(_ p: Profile) throws -> Profile {
        try ProfileJSON.decoder().decode(Profile.self, from: ProfileJSON.encoder().encode(p))
    }

    func testFullRoundTrip() throws {
        let p = sampleProfile()
        let back = try roundTrip(p)
        XCTAssertEqual(back, p)
        XCTAssertEqual(back.schemaVersion, Profile.currentSchemaVersion)
    }

    func testPerChannelOverridesRoundTripAndResolution() throws {
        var p = sampleProfile()
        XCTAssertTrue(p.isStereoLinked)
        let right = EQSettings(preampDB: -2, filters: [PEQFilter(frequency: 2000, gainDB: 3, q: 2)])
        p.channelOverrides = ChannelOverrides(right: right)
        XCTAssertFalse(p.isStereoLinked)
        XCTAssertEqual(p.eq(for: .left), p.baseEQ)
        XCTAssertEqual(p.eq(for: .right), right)
        XCTAssertEqual(try roundTrip(p), p)

        var s = p.stereoEQ
        s.right = s.left
        p.stereoEQ = s
        XCTAssertNil(p.channelOverrides, "linked pair collapses to base only")
    }

    func testPluginChainBlobRoundTrip() throws {
        struct AUState: Codable, Equatable { var component: String; var preset: [Int] }
        var p = sampleProfile()
        let entry = try PluginChainEntry(key: "au", encoding: AUState(component: "aufx:dely:appl", preset: [1, 2, 3]))
        p.pluginChain = [entry]
        let back = try roundTrip(p)
        XCTAssertEqual(try back.pluginChain[0].decode(as: AUState.self), AUState(component: "aufx:dely:appl", preset: [1, 2, 3]))
    }

    func testDatesAreMillisecondPrecisionAndISO() throws {
        let p = sampleProfile()
        let json = String(decoding: try ProfileJSON.encoder().encode(p), as: UTF8.self)
        XCTAssertTrue(json.contains("\"createdAt\" : \"2023-11-14T22:13:20.568Z\""), json)
    }

    func testMinimalOldFileDecodesWithDefaults() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Old"}"#
        let p = try ProfileJSON.decoder().decode(Profile.self, from: Data(json.utf8))
        XCTAssertEqual(p.schemaVersion, 1)
        XCTAssertEqual(p.name, "Old")
        XCTAssertEqual(p.filters, [])
        XCTAssertEqual(p.preampDB, 0)
        XCTAssertEqual(p.kind, .other)
        XCTAssertEqual(p.source, .manual)
        XCTAssertTrue(p.isStereoLinked)
    }

    func testNewerSchemaFieldsArePreservedAndUnknownEnumsFallBack() throws {
        let json = """
        {"schemaVersion": 7, "id": "6F9619FF-8B86-D011-B42D-00C04FC964FF", "name": "Future",
         "kind": "earbuds", "source": "cloud-sync", "preampDB": -3,
         "filters": [{"kind":"peaking","frequency":100,"gainDB":-2,"q":1,"enabled":true}],
         "loudnessCompensation": {"enabled": true, "refLevel": 83}, "tags": ["a", "b"]}
        """
        let p = try ProfileJSON.decoder().decode(Profile.self, from: Data(json.utf8))
        XCTAssertEqual(p.schemaVersion, 7)
        XCTAssertEqual(p.kind, .other)
        XCTAssertEqual(p.source, .manual)
        XCTAssertEqual(p.filters.count, 1)
        XCTAssertEqual(p.unknownFields["tags"], .array([.string("a"), .string("b")]))
        // Re-saving keeps the unknown fields.
        let resaved = try ProfileJSON.decoder().decode(Profile.self, from: ProfileJSON.encoder().encode(p))
        XCTAssertEqual(resaved.unknownFields, p.unknownFields)
        XCTAssertEqual(resaved.unknownFields["loudnessCompensation"],
                       .object(["enabled": .bool(true), "refLevel": .number(83)]))
    }

    func testUnknownFilterKindFailsLoudly() {
        let json = """
        {"id": "6F9619FF-8B86-D011-B42D-00C04FC964FF", "name": "X",
         "filters": [{"kind":"notch","frequency":100,"gainDB":0,"q":1,"enabled":true}]}
        """
        XCTAssertThrowsError(try ProfileJSON.decoder().decode(Profile.self, from: Data(json.utf8)))
    }

    func testInconsistentCurveIsRejectedNotCrashed() {
        let json = """
        {"id": "6F9619FF-8B86-D011-B42D-00C04FC964FF", "name": "X",
         "targetCurve": {"frequencies": [20, 100, 1000], "magnitudeDB": [0, 1]}}
        """
        XCTAssertThrowsError(try ProfileJSON.decoder().decode(Profile.self, from: Data(json.utf8))) { e in
            XCTAssertTrue("\(e)".contains("targetCurve"))
        }
    }

    func testResponseUsesCascade() {
        let p = Profile(name: "x", filters: [PEQFilter(frequency: 1000, gainDB: 6, q: 1)], preampDB: -6)
        let r = p.response(on: [1000])
        XCTAssertEqual(r.magnitudeDB[0], 0, accuracy: 1e-6)
    }
}

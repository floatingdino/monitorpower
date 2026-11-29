import Foundation
import MPProfile
import XCTest
@testable import mpcal

final class JSONShapeTests: MPCalTestCase {
    func testDevicesJSON() throws {
        let r = mpcal(["devices", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        let devices = try XCTUnwrap(try r.json()["devices"] as? [[String: Any]])
        XCTAssertEqual(devices.count, FakeDevices.standard.list.count)
        let usb = try XCTUnwrap(devices.first { $0["uid"] as? String == "fake-usb-uid" })
        for key in ["name", "uid", "manufacturer", "transport", "inputChannels", "outputChannels", "sampleRate",
                    "isDefaultInput", "isDefaultOutput", "isDefaultSystemOutput", "isHidden", "isVirtual"] {
            XCTAssertNotNil(usb[key], "missing \(key)")
        }
        XCTAssertEqual(usb["transport"] as? String, "usb")
        XCTAssertEqual(usb["isVirtual"] as? Bool, false)
        XCTAssertEqual(usb["isDefaultOutput"] as? Bool, true)
        XCTAssertEqual(usb["outputChannels"] as? Int, 4)
        let builtin = try XCTUnwrap(devices.first { $0["uid"] as? String == "fake-builtin" })
        XCTAssertEqual(builtin["outputDataSource"] as? String, "Headphones")

        let outs = try XCTUnwrap(try mpcal(["devices", "--inputs", "--json"]).json()["devices"] as? [[String: Any]])
        XCTAssertFalse(outs.contains { $0["uid"] as? String == "fake-builtin" })
    }

    func testDevicesHumanTable() {
        let r = mpcal(["devices", "--outputs"])
        XCTAssertEqual(r.code, 0)
        XCTAssertTrue(r.out.contains("UID"))
        XCTAssertTrue(r.out.contains("fake-loop-uid"))
        XCTAssertTrue(r.out.contains("default-out"))
    }

    func testTargetsListJSON() throws {
        let r = mpcal(["targets", "list", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        let targets = try XCTUnwrap(try r.json()["targets"] as? [[String: Any]])
        let flat = try XCTUnwrap(targets.first { $0["id"] as? String == "flat" })
        XCTAssertEqual(flat["builtIn"] as? Bool, true)
        for key in ["id", "name", "category", "builtIn", "isApproximation", "description", "attribution"] {
            XCTAssertNotNil(flat[key], "missing \(key)")
        }
        XCTAssertTrue(targets.contains { $0["id"] as? String == "headphone.harman-oe-2018" })
        let rooms = try XCTUnwrap(try mpcal(["targets", "--category", "room", "--json"]).json()["targets"] as? [[String: Any]])
        XCTAssertTrue(rooms.allSatisfy { $0["category"] as? String == "room" })
    }

    func testTargetsShowAndImport() throws {
        let show = try mpcal(["targets", "show", "room.harman-style", "--json"]).json()
        let resp = try XCTUnwrap(show["response"] as? [String: Any])
        let mags = try XCTUnwrap(resp["magnitudeDB"] as? [Double])
        XCTAssertGreaterThan(mags.first!, mags.last!, "Harman-style tilts down")

        let csv = path("my-target.csv")
        try "frequency,raw\n20,3\n1000,0\n20000,-3\n".write(toFile: csv, atomically: true, encoding: .utf8)
        let imp = mpcal(["targets", "import", csv, "--id", "custom.mine", "--name", "Mine", "--json"])
        XCTAssertEqual(imp.code, 0, imp.err)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path("Targets/custom.mine.json")))
        let targets = try XCTUnwrap(try mpcal(["targets", "--json"]).json()["targets"] as? [[String: Any]])
        let mine = try XCTUnwrap(targets.first { $0["id"] as? String == "custom.mine" })
        XCTAssertEqual(mine["builtIn"] as? Bool, false)
        XCTAssertEqual(mine["name"] as? String, "Mine")
        XCTAssertEqual(mpcal(["targets", "import", csv, "--id", "flat"]).code, MPCalExit.usage, "built-in ids are protected")
        XCTAssertEqual(mpcal(["targets", "show", "nope"]).code, 1)
    }

    func testProfileListJSON() throws {
        let empty = try mpcal(["profile", "list", "--json"]).json()
        XCTAssertEqual((empty["profiles"] as? [Any])?.count, 0)
        XCTAssertEqual(empty["globalBypass"] as? Bool, false)

        let eq = path("eq.txt")
        try "Preamp: -3.5 dB\nFilter 1: ON PK Fc 100 Hz Gain -4 dB Q 2\nFilter 2: ON LSC Fc 105 Hz Gain 2 dB Q 0.7\n"
            .write(toFile: eq, atomically: true, encoding: .utf8)
        XCTAssertEqual(mpcal(["profile", "import", eq, "--name", "Phones", "--kind", "headphones"]).code, 0)
        XCTAssertEqual(mpcal(["profile", "assign", "Phones", "--match-uid", "U1"]).code, 0)
        XCTAssertEqual(mpcal(["profile", "default", "Phones"]).code, 0)
        let j = try mpcal(["profile", "list", "--json"]).json()
        let profiles = try XCTUnwrap(j["profiles"] as? [[String: Any]])
        XCTAssertEqual(profiles.count, 1)
        let p = profiles[0]
        for key in ["id", "name", "kind", "source", "filterCount", "preampDB", "stereoLinked", "createdAt", "modifiedAt",
                    "isDefault", "assignedTo"] {
            XCTAssertNotNil(p[key], "missing \(key)")
        }
        XCTAssertEqual(p["name"] as? String, "Phones")
        XCTAssertEqual(p["kind"] as? String, "headphones")
        XCTAssertEqual(p["filterCount"] as? Int, 2)
        XCTAssertEqual(p["preampDB"] as? Double, -3.5)
        XCTAssertEqual(p["isDefault"] as? Bool, true)
        XCTAssertEqual(p["assignedTo"] as? [String], ["uid U1"])
        XCTAssertEqual(j["defaultProfileID"] as? String, p["id"] as? String)
    }
}

final class ProfileManagementTests: MPCalTestCase {
    private func importEQ(_ name: String, gain: Double = -4) throws {
        let eq = path("\(UUID().uuidString).txt")
        try "Preamp: -2 dB\nFilter 1: ON PK Fc 1000 Hz Gain \(gain) dB Q 1.5\n".write(toFile: eq, atomically: true, encoding: .utf8)
        let r = mpcal(["profile", "import", eq, "--name", name])
        XCTAssertEqual(r.code, 0, r.err)
    }

    func testRenameDuplicateShowAndReferences() throws {
        try importEQ("Alpha")
        XCTAssertEqual(mpcal(["profile", "rename", "alpha", "Beta"]).code, 0, "names match case-insensitively")
        XCTAssertEqual(mpcal(["profile", "show", "Alpha"]).code, 1)
        let show = try mpcal(["profile", "show", "Beta", "--json"]).json()
        let id = try XCTUnwrap((show["profile"] as? [String: Any])?["id"] as? String)
        XCTAssertEqual(mpcal(["profile", "show", String(id.prefix(8))]).code, 0, "unique id prefix")
        XCTAssertEqual(mpcal(["profile", "show", id]).code, 0, "full id")
        XCTAssertEqual(mpcal(["profile", "duplicate", "Beta"]).code, 0)
        XCTAssertEqual(mpcal(["profile", "show", "Beta copy"]).code, 0)
        XCTAssertEqual(mpcal(["profile", "duplicate", "Beta", "--name", "Beta copy"]).code, 0)
        let ambiguous = mpcal(["profile", "show", "Beta copy"])
        XCTAssertEqual(ambiguous.code, MPCalExit.usage)
        XCTAssertTrue(ambiguous.err.contains("Several profiles"))
        let human = mpcal(["profile", "show", "Beta"])
        XCTAssertTrue(human.out.contains("1000.0"), human.out)
    }

    func testAssignResolveBypassDefaultUnassign() throws {
        try importEQ("Speakers")
        try importEQ("Phones", gain: 3)
        XCTAssertEqual(mpcal(["profile", "assign", "Speakers", "--device", "Built-in Output"]).code, 0)
        XCTAssertEqual(mpcal(["profile", "assign", "Phones", "--device", "fake-builtin", "--data-source", "Headphones"]).code, 0)

        // Live device: its current data source is "Headphones" → the more specific rule wins.
        var r = try mpcal(["profile", "resolve", "--device", "Built-in Output", "--json"]).json()
        XCTAssertEqual(r["profileName"] as? String, "Phones")
        XCTAssertEqual(r["reason"] as? String, "rule:uid+data-source")
        r = try mpcal(["profile", "resolve", "--match-uid", "fake-builtin", "--data-source", "Internal Speakers", "--json"]).json()
        XCTAssertEqual(r["profileName"] as? String, "Speakers")
        XCTAssertEqual(r["reason"] as? String, "rule:uid")

        r = try mpcal(["profile", "resolve", "--match-uid", "other", "--json"]).json()
        XCTAssertEqual(r["reason"] as? String, "no-match")
        XCTAssertNil(r["profileID"])
        XCTAssertEqual(mpcal(["profile", "default", "Speakers"]).code, 0)
        r = try mpcal(["profile", "resolve", "--match-uid", "other", "--json"]).json()
        XCTAssertEqual(r["reason"] as? String, "default-profile")

        XCTAssertEqual(mpcal(["profile", "bypass", "on", "--match-uid", "fake-builtin"]).code, 0)
        r = try mpcal(["profile", "resolve", "--match-uid", "fake-builtin", "--json"]).json()
        XCTAssertEqual(r["bypassed"] as? Bool, true)
        XCTAssertEqual(mpcal(["profile", "bypass", "off", "--match-uid", "fake-builtin"]).code, 0)
        XCTAssertEqual(mpcal(["profile", "bypass", "on"]).code, 0)
        r = try mpcal(["profile", "resolve", "--match-uid", "fake-builtin", "--data-source", "Headphones", "--json"]).json()
        XCTAssertEqual(r["reason"] as? String, "global-bypass")
        XCTAssertEqual(mpcal(["profile", "bypass", "off"]).code, 0)

        XCTAssertEqual(mpcal(["profile", "unassign", "--match-uid", "fake-builtin", "--data-source", "Headphones"]).code, 0)
        r = try mpcal(["profile", "resolve", "--match-uid", "fake-builtin", "--data-source", "Headphones", "--json"]).json()
        XCTAssertEqual(r["profileName"] as? String, "Speakers")
        XCTAssertEqual(mpcal(["profile", "default", "none"]).code, 0)
        XCTAssertNil(ProfileStore(directory: store).loadAssignments().table.defaultProfileID)

        XCTAssertEqual(mpcal(["profile", "assign", "Speakers"]).code, MPCalExit.usage, "needs an output")
        XCTAssertEqual(mpcal(["profile", "assign", "Speakers", "--device", "No Such Device"]).code, 1)
    }

    func testPermanentDeleteRemovesAssignments() throws {
        try importEQ("Gone")
        XCTAssertEqual(mpcal(["profile", "assign", "Gone", "--match-name", "Some Device"]).code, 0)
        XCTAssertEqual(mpcal(["profile", "default", "Gone"]).code, 0)
        let r = mpcal(["profile", "delete", "Gone", "--permanent"])
        XCTAssertEqual(r.code, 0, r.err)
        let s = ProfileStore(directory: store)
        XCTAssertTrue(s.loadAll().profiles.isEmpty)
        XCTAssertTrue(s.loadAssignments().table.assignments.isEmpty)
        XCTAssertNil(s.loadAssignments().table.defaultProfileID)
        XCTAssertEqual(mpcal(["profile", "delete", "Gone", "--permanent"]).code, 1)
    }

    func testImportErrors() throws {
        let bad = path("bad.txt")
        try "Filter 1: ON PK Fc abc Hz Gain 1 dB Q 1\n".write(toFile: bad, atomically: true, encoding: .utf8)
        let r = mpcal(["profile", "import", bad])
        XCTAssertEqual(r.code, 1)
        XCTAssertTrue(r.err.contains("Cannot import"), r.err)
        XCTAssertEqual(mpcal(["profile", "import", path("missing.txt")]).code, 1)
        XCTAssertTrue(ProfileStore(directory: store).loadAll().profiles.isEmpty)
    }
}

final class StoreIsolationTests: MPCalTestCase {
    func testStoreOptionAndEnvironmentOverride() throws {
        let g = try GlobalOptions.parse(["--store", store.path])
        let none = try GlobalOptions.parse([])
        XCTAssertEqual(CalContext(global: g, environment: [:]).storeDirectory.standardizedFileURL, store.standardizedFileURL)
        XCTAssertEqual(CalContext(global: none, environment: ["MPCAL_STORE": "/tmp/x"]).storeDirectory.path, "/tmp/x")
        XCTAssertEqual(CalContext(global: g, environment: ["MPCAL_STORE": "/tmp/x"]).storeDirectory.standardizedFileURL,
                       store.standardizedFileURL, "--store wins over the environment")
        XCTAssertEqual(CalContext(global: none, environment: [:]).storeDirectory, ProfileStore.defaultDirectory)
    }

    func testEverythingLandsInTheTempStore() throws {
        let defaultProfiles = ProfileStore.defaultDirectory.appendingPathComponent("Profiles")
        let before = (try? FileManager.default.contentsOfDirectory(atPath: defaultProfiles.path)) ?? []

        let eq = path("eq.txt")
        try "Preamp: -1 dB\nFilter 1: ON PK Fc 500 Hz Gain -2 dB Q 1\n".write(toFile: eq, atomically: true, encoding: .utf8)
        XCTAssertEqual(mpcal(["profile", "import", eq, "--name", "Isolated"]).code, 0)
        XCTAssertEqual(mpcal(["profile", "assign", "Isolated", "--match-uid", "X"]).code, 0)
        let csv = path("t.csv")
        try "20,0\n20000,0\n".write(toFile: csv, atomically: true, encoding: .utf8)
        XCTAssertEqual(mpcal(["targets", "import", csv]).code, 0)

        let profiles = try FileManager.default.contentsOfDirectory(atPath: path("Profiles"))
        XCTAssertEqual(profiles.filter { $0.hasSuffix(".json") }.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path("assignments.json")))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path("Targets/custom.t.json")))

        let after = (try? FileManager.default.contentsOfDirectory(atPath: defaultProfiles.path)) ?? []
        XCTAssertEqual(before, after, "the real Application Support store must not change")

        // A second, separate store sees nothing.
        let other = store.appendingPathComponent("other").path
        let j = try mpcal(["profile", "list", "--json", "--store", other]).json()
        XCTAssertEqual((j["profiles"] as? [Any])?.count, 0)
    }
}

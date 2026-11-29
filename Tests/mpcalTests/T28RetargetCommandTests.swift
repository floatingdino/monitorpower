import Foundation
import MPCore
import MPProfile
import XCTest
@testable import mpcal

/// T28: `fit` stores what a refit needs; `profile retarget` equals a fresh `fit` to the new target (single,
/// separate and linked left/right), caches fits for instant switching, refuses imports clearly, and an AutoEq
/// import retargets like `autoeq import --refit-target`.
final class T28RetargetCommandTests: MPCalTestCase {
    private let other = "room.bk-1974"

    private func writeSpeaker(_ name: String, _ filters: [PEQFilter], offset: Double = 0) throws -> String {
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 48)
        let r = FilterCascade.response(filters: filters, frequencies: grid, sampleRate: 48_000)
        let doc = MeasurementDocument(source: "synthetic", label: name,
                                      response: FrequencyResponse(frequencies: grid, magnitudeDB: r.magnitudeDB.map { $0 + offset - 20 }))
        let p = path(name + ".json")
        try doc.write(to: URL(fileURLWithPath: p))
        return p
    }

    private var profileStore: ProfileStore { ProfileStore(directory: store, trash: MPCalEnvironment.trash) }

    private func stored(_ name: String) throws -> Profile {
        try XCTUnwrap(profileStore.loadAll().profiles.first { $0.name == name })
    }

    private func filters(_ any: Any?) throws -> [PEQFilter] {
        let data = try JSONSerialization.data(withJSONObject: try XCTUnwrap(any))
        return try JSONDecoder().decode([PEQFilter].self, from: data)
    }

    func testSingleRetargetEqualsFreshFitAndCaches() throws {
        let m = try writeSpeaker("m", [PEQFilter(kind: .peaking, frequency: 150, gainDB: 6, q: 3), PEQFilter(kind: .peaking, frequency: 4000, gainDB: -4, q: 2)])
        let common = ["--measurement", m, "--preset", "generic", "--max-filters", "4", "--fmin", "30", "--fmax", "16000"]
        XCTAssertEqual(mpcal(["fit"] + common + ["--target", "flat", "--save-profile", "--name", "Desk"]).code, 0)
        let p0 = try stored("Desk")
        XCTAssertEqual(p0.fitRecipe?.origin, .calibration)
        XCTAssertEqual(p0.fitRecipe?.preset, "generic")
        XCTAssertEqual(p0.fitRecipe?.measurementIDs, [p0.measurements[0].id])
        XCTAssertEqual(p0.instantTargetIDs, ["flat"])

        let fresh = mpcal(["fit"] + common + ["--target", other, "--json"])
        XCTAssertEqual(fresh.code, 0, fresh.err)
        let fj = try fresh.json()

        let r = mpcal(["profile", "retarget", "Desk", "--target", other, "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        let j = try r.json()
        XCTAssertEqual(j["fromCache"] as? Bool, false)
        XCTAssertEqual(j["basis"] as? String, "measurement")
        XCTAssertEqual(j["previousTarget"] as? String, "flat")
        XCTAssertEqual(j["saved"] as? Bool, true)
        let left = try XCTUnwrap(j["left"] as? [String: Any])
        XCTAssertEqual(try filters(left["filters"]), try filters(fj["filters"]), "retarget == fresh fit")
        XCTAssertEqual(left["preampDB"] as? Double, fj["preampDB"] as? Double)
        XCTAssertEqual(j["instantTargets"] as? [String], [other, "flat"])
        XCTAssertEqual(try stored("Desk").targetID, other)

        let back = mpcal(["profile", "retarget", "Desk", "--target", "flat", "--json"])
        XCTAssertEqual(try back.json()["fromCache"] as? Bool, true)
        XCTAssertEqual(try stored("Desk").stereoEQ, p0.stereoEQ)
        let same = mpcal(["profile", "retarget", "Desk", "--target", "flat"])
        XCTAssertEqual(same.code, 0)
        XCTAssertTrue(same.out.contains("nothing changed"), same.out)
        let forced = mpcal(["profile", "retarget", "Desk", "--target", "flat", "--refit", "--json"])
        XCTAssertEqual(try forced.json()["fromCache"] as? Bool, false)
        XCTAssertEqual(try stored("Desk").stereoEQ, p0.stereoEQ, "deterministic")

        let show = mpcal(["profile", "show", "Desk"])
        XCTAssertTrue(show.out.contains("Instant targets"), show.out)
        XCTAssertTrue(show.out.contains("calibration's settings"), show.out)
    }

    func testLeftRightRetargetEqualsFreshFits() throws {
        let l = try writeSpeaker("l", [PEQFilter(kind: .peaking, frequency: 150, gainDB: 6, q: 3)], offset: 2)
        let rr = try writeSpeaker("r", [PEQFilter(kind: .peaking, frequency: 2000, gainDB: 5, q: 2)])
        for link in [false, true] {
            let name = link ? "Linked" : "Separate"
            let common = ["--measurement-left", l, "--measurement-right", rr, "--preset", "generic", "--max-filters", "3",
                          "--fmin", "30", "--fmax", "16000"] + (link ? ["--link"] : [])
            XCTAssertEqual(mpcal(["fit"] + common + ["--target", "flat", "--save-profile", "--name", name]).code, 0)
            XCTAssertEqual(try stored(name).fitRecipe?.mode, link ? .linked : .separate)
            let fresh = try XCTUnwrap(try mpcal(["fit"] + common + ["--target", other, "--json"]).json()["stereo"] as? [String: Any])
            let r = mpcal(["profile", "retarget", name, "--target", other, "--json"])
            XCTAssertEqual(r.code, 0, r.err)
            let p = try stored(name)
            for ch in ["left", "right"] {
                let fc = try XCTUnwrap(fresh[ch] as? [String: Any])
                let eq = p.eq(for: ch == "left" ? .left : .right)
                XCTAssertEqual(eq.filters, try filters(fc["filters"]), "\(name) \(ch)")
                XCTAssertEqual(eq.preampDB, fc["preampDB"] as? Double, "\(name) \(ch)")
            }
        }
    }

    func testImportedProfileRefusesDryRunAndUnknownTarget() throws {
        let apo = path("eq.txt")
        try "Preamp: -3 dB\nFilter 1: ON PK Fc 1000 Hz Gain -3 dB Q 1\n".write(toFile: apo, atomically: true, encoding: .utf8)
        XCTAssertEqual(mpcal(["profile", "import", apo, "--name", "File"]).code, 0)
        let r = mpcal(["profile", "retarget", "File", "--target", "flat", "--json"])
        XCTAssertEqual(r.code, MPCalExit.failure)
        XCTAssertTrue(r.err.contains("\"cannot-retarget\""), r.err)
        XCTAssertTrue(r.err.contains("can't be refitted"), r.err)

        let m = try writeSpeaker("m2", [PEQFilter(kind: .peaking, frequency: 300, gainDB: 5, q: 3)])
        XCTAssertEqual(mpcal(["fit", "--measurement", m, "--preset", "generic", "--max-filters", "3", "--target", "flat",
                              "--save-profile", "--name", "D"]).code, 0)
        let dry = mpcal(["profile", "retarget", "D", "--target", other, "--dry-run", "--json"])
        XCTAssertEqual(dry.code, 0, dry.err)
        XCTAssertEqual(try dry.json()["saved"] as? Bool, false)
        XCTAssertEqual(try stored("D").targetID, "flat")
        XCTAssertEqual(mpcal(["profile", "retarget", "D", "--target", "nope"]).code, MPCalExit.failure)
        XCTAssertEqual(mpcal(["profile", "retarget", "D"]).code, MPCalExit.usage, "--target is required")
    }

    func testAutoEqImportRetargetsLikeRefitTarget() throws {
        let t = FakeAutoEqTransport()
        t.csvText = T23CommandTests.csv
        MPCalEnvironment.autoEqTransportFactory = { t }
        XCTAssertEqual(mpcal(["profile", "autoeq", "import", "Acme Studio 100", "--source", "oratory1990", "--cache", path("c"),
                              "--name", "Plain"]).code, 0)
        XCTAssertEqual(mpcal(["profile", "autoeq", "import", "Acme Studio 100", "--source", "oratory1990", "--cache", path("c"),
                              "--name", "Refitted", "--refit-target", "flat"]).code, 0)
        let own = try stored("Plain").filters
        let r = mpcal(["profile", "retarget", "Plain", "--target", "flat", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertEqual(try r.json()["basis"] as? String, "measurement-defaults")
        let a = try stored("Plain"), b = try stored("Refitted")
        XCTAssertEqual(a.filters, b.filters)
        XCTAssertEqual(a.preampDB, b.preampDB)
        // AutoEq's own filters stay one switch away.
        XCTAssertEqual(mpcal(["profile", "retarget", "Plain", "--target", "original"]).code, 0)
        XCTAssertEqual(try stored("Plain").filters, own)
        XCTAssertNil(try stored("Plain").targetID)
    }
}

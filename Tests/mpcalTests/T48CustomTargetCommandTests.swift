import Foundation
import MPCore
import MPCurves
import MPProfile
import XCTest
@testable import mpcal

/// T48: custom (editor-made) targets in the store work with `--target`; their correction limit narrows the fit band
/// of `fit` and `profile retarget` (retarget == fresh fit); `targets export` / `targets import` round-trip the nodes.
final class T48CustomTargetCommandTests: MPCalTestCase {
    private func writeMeasurement() throws -> String {
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 48)
        let filters = [PEQFilter(kind: .peaking, frequency: 50, gainDB: 6, q: 3), PEQFilter(kind: .peaking, frequency: 150, gainDB: 6, q: 3),
                       PEQFilter(kind: .peaking, frequency: 4000, gainDB: -4, q: 2), PEQFilter(kind: .peaking, frequency: 14_000, gainDB: 5, q: 2)]
        let r = FilterCascade.response(filters: filters, frequencies: grid, sampleRate: 48_000)
        let doc = MeasurementDocument(source: "synthetic", label: "m",
                                      response: FrequencyResponse(frequencies: grid, magnitudeDB: r.magnitudeDB.map { $0 - 20 }))
        let p = path("m.json")
        try doc.write(to: URL(fileURLWithPath: p))
        return p
    }

    /// Saves a custom target the way the app does (`<store>/Targets/<id>.json`).
    private func saveCustom(limit: TargetCorrectionLimit?) throws -> TargetCurve {
        var t = EditableTarget(nodes: [TargetNode(frequency: 20, levelDB: 4), TargetNode(frequency: 120, levelDB: 3),
                                       TargetNode(frequency: 1000, levelDB: 0), TargetNode(frequency: 20_000, levelDB: -3)])
        t.correctionLimit = limit
        let c = try t.targetCurve(id: "user.t48test", displayName: "T48 custom")
        let dir = store.appendingPathComponent("Targets", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(c).write(to: dir.appendingPathComponent("user.t48test.json"))
        return c
    }

    private func filters(_ any: Any?) throws -> [PEQFilter] {
        try JSONDecoder().decode([PEQFilter].self, from: JSONSerialization.data(withJSONObject: try XCTUnwrap(any)))
    }

    func testCorrectionLimitNarrowsFitAndRetargetEqualsFreshFit() throws {
        let m = try writeMeasurement()
        _ = try saveCustom(limit: TargetCorrectionLimit(lowHz: 100, highHz: 8000))
        let common = ["--measurement", m, "--preset", "generic", "--max-filters", "6"]
        // fit --target <custom id> with a limit == fit with that band given explicitly.
        let limited = mpcal(["fit"] + common + ["--target", "user.t48test", "--json"])
        XCTAssertEqual(limited.code, 0, limited.err)
        let explicit = mpcal(["fit"] + common + ["--fmin", "100", "--fmax", "8000", "--target", "user.t48test", "--json"])
        XCTAssertEqual(explicit.code, 0, explicit.err)
        let lf = try filters(try limited.json()["filters"])
        XCTAssertEqual(lf, try filters(try explicit.json()["filters"]))
        XCTAssertTrue(lf.allSatisfy { $0.frequency >= 100 && $0.frequency <= 8000 }, "\(lf)")

        // A profile fitted to flat, retargeted to the custom target == the fresh fit above.
        XCTAssertEqual(mpcal(["fit"] + common + ["--target", "flat", "--save-profile", "--name", "Desk"]).code, 0)
        let r = mpcal(["profile", "retarget", "Desk", "--target", "user.t48test", "--json"])
        XCTAssertEqual(r.code, 0, r.err)
        let left = try XCTUnwrap(try r.json()["left"] as? [String: Any])
        XCTAssertEqual(try filters(left["filters"]), lf, "retarget == fresh fit")
        let p = try XCTUnwrap(ProfileStore(directory: store, trash: MPCalEnvironment.trash).loadAll().profiles.first { $0.name == "Desk" })
        XCTAssertEqual(p.targetID, "user.t48test")
        guard case .object(let cfg)? = p.fitRecipe?.config, case .number(let fmin)? = cfg["fmin"], case .number(let fmax)? = cfg["fmax"] else {
            return XCTFail("recipe config expected")
        }
        XCTAssertLessThan(fmin, 100, "the stored recipe keeps the full band")
        XCTAssertGreaterThan(fmax, 8000)
    }

    func testTargetsListExportAndImportRoundTrip() throws {
        let c = try saveCustom(limit: TargetCorrectionLimit(lowHz: 30, highHz: 16_000))
        let list = mpcal(["targets", "list", "--json"])
        XCTAssertEqual(list.code, 0, list.err)
        let entries = try XCTUnwrap(try list.json()["targets"] as? [[String: Any]])
        let e = try XCTUnwrap(entries.first { $0["id"] as? String == c.id })
        XCTAssertEqual(e["custom"] as? Bool, true)
        XCTAssertEqual(e["correctionLimit"] as? [Double], [30, 16_000])

        let out = path("exported.csv")
        let ex = mpcal(["targets", "export", c.id, "--output", out])
        XCTAssertEqual(ex.code, 0, ex.err)
        let text = try String(contentsOfFile: out, encoding: .utf8)
        XCTAssertTrue(text.contains("frequency,dB"))
        let im = mpcal(["targets", "import", out, "--id", "custom.back", "--name", "Back"])
        XCTAssertEqual(im.code, 0, im.err)
        let back = try JSONDecoder().decode(TargetCurve.self, from: Data(contentsOf: store.appendingPathComponent("Targets/custom.back.json")))
        XCTAssertEqual(back.editorData?.nodes, c.editorData?.nodes)
        XCTAssertEqual(back.correctionLimit, c.correctionLimit)
        XCTAssertEqual(back.displayName, "Back")
        // stdout export of a built-in.
        let bi = mpcal(["targets", "export", "room.bk-1974"])
        XCTAssertEqual(bi.code, 0, bi.err)
        XCTAssertTrue(bi.out.contains("# mp-node:"))
    }
}

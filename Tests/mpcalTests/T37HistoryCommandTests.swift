import Foundation
import MPCore
import MPProfile
import XCTest
@testable import mpcal

/// T37: `fit --save-profile` keeps the measurement in the history; `history list|show|compare|delete|add` with
/// --json; the drift check against a profile; migration of profiles saved before the history existed.
final class T37HistoryCommandTests: MPCalTestCase {
    private var history: MeasurementHistoryStore { MeasurementHistoryStore(directory: store, trash: MPCalEnvironment.trash) }

    /// A measurement file of "Fake Speakers USB" output 0 (capture info included) with optional bumps.
    private func writeMeasurement(_ name: String, bumps: [PEQFilter] = [], level: Double = -20, outputChannel: Int = 0,
                                  date: Date = Date(timeIntervalSince1970: 1_900_000_000)) throws -> String {
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 48)
        let r = FilterCascade.response(filters: [PEQFilter(kind: .peaking, frequency: 150, gainDB: 5, q: 3)] + bumps,
                                       frequencies: grid, sampleRate: 48_000)
        var doc = MeasurementDocument(createdAt: date, source: "measure", label: name,
                                      response: FrequencyResponse(frequencies: grid, magnitudeDB: r.magnitudeDB.map { $0 + level }))
        let dev = FakeDevices.standard.list[0]
        doc.capture = CaptureInfo(output: dev, outputChannel: outputChannel, outputChannels: [outputChannel], input: dev, inputChannel: 0,
                                  loopbackChannel: nil, sampleRate: 48_000, appliedGainDB: 0, reportedRoundTripFrames: 0,
                                  usedPrivateAggregate: false, overloadCount: 0, discontinuityCount: 0)
        let p = path(name + ".json")
        try doc.write(to: URL(fileURLWithPath: p))
        return p
    }

    func testFitSavesHistoryAndListShowCompareDelete() throws {
        let m1 = try writeMeasurement("m1")
        XCTAssertEqual(mpcal(["fit", "--measurement", m1, "--target", "flat", "--preset", "generic", "--save-profile", "--name", "Desk"]).code, 0)
        let entries = history.loadAll().entries
        XCTAssertEqual(entries.count, 1)
        let e1 = entries[0]
        XCTAssertEqual(e1.origin, .mpcal)
        XCTAssertEqual(e1.output.deviceUID, "fake-usb-uid")
        XCTAssertEqual(e1.outputChannels, [0])
        XCTAssertEqual(e1.profileName, "Desk")
        let desk = try XCTUnwrap(ProfileStore(directory: store, trash: MPCalEnvironment.trash).loadAll().profiles.first)
        XCTAssertEqual(e1.curves.map(\.id), desk.measurements.map(\.id), "same ids as the profile's snapshots")

        // list --json: one output, one entry, no drift against its own measurement (not assigned yet → no drift either).
        let list = mpcal(["history", "list", "--json"])
        XCTAssertEqual(list.code, 0, list.err)
        let outputs = try XCTUnwrap(try list.json()["outputs"] as? [[String: Any]])
        XCTAssertEqual(outputs.count, 1)
        XCTAssertEqual((outputs[0]["entries"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual(try list.json()["migrated"] as? Int, 0, "the fit's entry already holds the profile's snapshot")

        // Assign the profile and add a re-measurement with a moved bass mode: the list shows drift.
        XCTAssertEqual(mpcal(["profile", "assign", "Desk", "--match-uid", "fake-usb-uid"]).code, 0)
        let m2 = try writeMeasurement("m2", bumps: [PEQFilter(kind: .peaking, frequency: 70, gainDB: 8, q: 2)], level: -14,
                                  date: Date(timeIntervalSince1970: 1_900_086_400))
        let add = mpcal(["history", "add", m2, "--label", "After moving the desk", "--json"])
        XCTAssertEqual(add.code, 0, add.err)
        let addedID = try XCTUnwrap((try add.json()["added"] as? [String: Any])?["id"] as? String)
        let list2 = try mpcal(["history", "list", "--json"]).json()
        let group = try XCTUnwrap((list2["outputs"] as? [[String: Any]])?.first)
        XCTAssertEqual((group["entries"] as? [[String: Any]])?.first?["id"] as? String, addedID, "newest first")
        XCTAssertTrue((group["driftNote"] as? String)?.contains("consider refitting") == true, "\(group)")
        XCTAssertTrue(mpcal(["history", "list"]).out.contains("Drift:"))

        // show
        let show = mpcal(["history", "show", "latest", "--json"])
        XCTAssertEqual(show.code, 0, show.err)
        let entry = try XCTUnwrap(try show.json()["entry"] as? [String: Any])
        XCTAssertEqual(entry["label"] as? String, "After moving the desk")
        XCTAssertEqual((entry["curves"] as? [Any])?.count, 1)
        XCTAssertTrue(mpcal(["history", "show", String(addedID.prefix(8))]).out.contains("Fake Speakers USB"))

        // compare entry vs entry, and the drift check against the profile.
        let cmp = mpcal(["history", "compare", e1.id.uuidString, addedID, "--json"])
        XCTAssertEqual(cmp.code, 0, cmp.err)
        let cj = try cmp.json()
        XCTAssertEqual(cj["exceedsThreshold"] as? Bool, true)
        let report = try XCTUnwrap(cj["report"] as? [String: Any])
        let ch = try XCTUnwrap((report["channels"] as? [[String: Any]])?.first?["comparison"] as? [String: Any])
        XCTAssertEqual(try XCTUnwrap(ch["levelOffsetDB"] as? Double), 6, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(ch["maxDeviationFrequency"] as? Double), 70, accuracy: 15)
        let drift = mpcal(["history", "compare", "latest", "--profile", "Desk"])
        XCTAssertEqual(drift.code, 0, drift.err)
        XCTAssertTrue(drift.out.contains("consider refitting"), drift.out)
        let none = mpcal(["history", "compare", e1.id.uuidString, "--profile", "Desk"])
        XCTAssertTrue(none.out.contains("no drift"), none.out)
        XCTAssertEqual(mpcal(["history", "compare", "latest"]).code, 64)

        // delete → Trash (the test trash), not re-created by the migration.
        let del = mpcal(["history", "delete", addedID, "--json"])
        XCTAssertEqual(del.code, 0, del.err)
        XCTAssertEqual(history.loadAll().entries.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path("TestTrash/\(addedID).json")))
        XCTAssertEqual(mpcal(["history", "delete", "latest"]).code, 64)
        XCTAssertEqual(mpcal(["history", "show", "nope"]).code, 1)
    }

    func testLeftRightFitAndMigrationAndFilter() throws {
        let l = try writeMeasurement("l", outputChannel: 2), r = try writeMeasurement("r", level: -22, outputChannel: 3)
        XCTAssertEqual(mpcal(["fit", "--measurement-left", l, "--measurement-right", r, "--target", "flat", "--preset", "generic",
                              "--save-profile", "--name", "Pair"]).code, 0)
        let e = try XCTUnwrap(history.loadAll().entries.first)
        XCTAssertTrue(e.isLeftRight)
        XCTAssertEqual(e.output.pair, ChannelPair(2, 3))
        XCTAssertEqual(e.outputChannels, [2, 3])

        // A measured profile saved without the history (an older build): appears on first `history list`.
        let profiles = ProfileStore(directory: store, trash: MPCalEnvironment.trash)
        let snap = MeasurementSnapshot(label: "Old", date: Date(timeIntervalSince1970: 1_800_000_000),
                                       raw: try MeasurementDocument.load(l).response)
        let old = try profiles.save(Profile(name: "Old room", measurements: [snap], source: .measured))
        try profiles.updateAssignments { $0.assign(old.id, to: .name("Living Room DAC")) }
        let before = try Data(contentsOf: profiles.url(for: old.id))
        let list = try mpcal(["history", "list", "--json"]).json()
        XCTAssertEqual(list["migrated"] as? Int, 1)
        XCTAssertEqual((list["outputs"] as? [Any])?.count, 2)
        XCTAssertEqual(try Data(contentsOf: profiles.url(for: old.id)), before, "migration never rewrites profiles")
        XCTAssertEqual(try mpcal(["history", "list", "--json"]).json()["migrated"] as? Int, 0)

        let filtered = try mpcal(["history", "list", "--match-name", "living room dac", "--json"]).json()
        let outs = try XCTUnwrap(filtered["outputs"] as? [[String: Any]])
        XCTAssertEqual(outs.count, 1)
        XCTAssertEqual(outs[0]["output"] as? String, "Living Room DAC")
        XCTAssertTrue(mpcal(["history", "--help"]).out.contains("compare"))
    }

    func testEmptyHistory() {
        let r = mpcal(["history"])
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertTrue(r.out.contains("No measurement history"), r.out)
    }
}

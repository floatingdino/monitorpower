import Foundation
import MPCore
import XCTest
@testable import MPProfile

/// T37: history entry model + store (round trip, prune, delete, migration from profile snapshots), the drift
/// function on synthetic curves, and replacing a profile's measurement with a history entry.
final class T37HistoryTests: XCTestCase {
    private let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 24)
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private var dir: URL!

    override func setUpWithError() throws { dir = try makeTempDir() }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func store(cap: Int = MeasurementHistoryStore.defaultMaxEntriesPerOutput) -> MeasurementHistoryStore {
        MeasurementHistoryStore(directory: dir, maxEntriesPerOutput: cap, trash: testTrash)
    }

    /// A curve: flat at `level` plus optional peaking bumps.
    private func curve(level: Double = -20, bumps: [PEQFilter] = []) -> FrequencyResponse {
        let eq = FilterCascade.response(filters: bumps, frequencies: grid, sampleRate: 48_000)
        return FrequencyResponse(frequencies: grid, magnitudeDB: eq.magnitudeDB.map { $0 + level })
    }

    private let desk = HistoryOutput(deviceUID: "uid-desk", deviceName: "Desk Interface")

    private func entry(_ date: Date, output: HistoryOutput? = nil, level: Double = -20) -> MeasurementHistoryEntry {
        MeasurementHistoryEntry(date: date, output: output ?? desk, outputChannels: [0, 1], origin: .wizard, label: "Listening position",
                                micCalibration: "umik.txt", sweep: .init(durationSeconds: 6, repeats: 2, levelDBFS: -30, sampleRate: 48_000),
                                quality: .init(verdict: "pass", usableRange: 30...18_000, notes: ["fine"]),
                                curves: [.init(label: "Listening position", response: curve(level: level))])
    }

    /// A measured profile (single fit) with a recipe whose band is `fmin`…`fmax`.
    private func measuredProfile(raw: FrequencyResponse, fmin: Double = 20, fmax: Double = 20_000) -> Profile {
        let snap = MeasurementSnapshot(label: "MLP", date: t0, raw: raw)
        var p = Profile(name: "Desk", kind: .speakers, filters: [PEQFilter(kind: .peaking, frequency: 100, gainDB: -3, q: 2)],
                        targetID: "flat", measurements: [snap], createdAt: t0, source: .measured,
                        fitRecipe: FitRecipe(mode: .single, preset: "room", config: .object(["fmin": .number(fmin), "fmax": .number(fmax)]),
                                             measurementIDs: [snap.id]))
        p.stashActiveFit(name: "Flat", now: t0)
        return p
    }

    // MARK: Model / store

    func testRoundTripAndOrdering() throws {
        let s = store()
        let a = entry(t0), b = entry(t0.addingTimeInterval(60))
        try s.save(a); try s.save(b)
        let (all, issues) = s.loadAll()
        XCTAssertTrue(issues.isEmpty)
        XCTAssertEqual(all.map(\.id), [b.id, a.id], "newest first")
        XCTAssertEqual(try s.load(id: a.id), a)
        XCTAssertEqual(s.entries(forOutputKey: desk.key).count, 2)
        let json = try String(contentsOf: s.url(for: a.id), encoding: .utf8)
        XCTAssertTrue(json.contains("\"schemaVersion\" : 1"), json)
        XCTAssertTrue(s.historyDirectory.path.hasPrefix(dir.path), "never outside the given directory")
        // Lenient decoding: unknown origin, missing optional fields.
        let minimal = """
        {"id":"\(UUID().uuidString)","date":"2026-01-01T00:00:00Z","origin":"future-kind","curves":[]}
        """
        let e = try ProfileJSON.decoder().decode(MeasurementHistoryEntry.self, from: Data(minimal.utf8))
        XCTAssertEqual(e.origin, .imported)
        XCTAssertEqual(e.output, .unknown)
        // Inconsistent curves are rejected, and reported (not loaded) by the store.
        let bad = """
        {"id":"\(UUID().uuidString)","curves":[{"id":"\(UUID().uuidString)","label":"","response":{"frequencies":[100,200],"magnitudeDB":[0]}}]}
        """
        XCTAssertThrowsError(try ProfileJSON.decoder().decode(MeasurementHistoryEntry.self, from: Data(bad.utf8)))
        try Data(bad.utf8).write(to: s.historyDirectory.appendingPathComponent("\(UUID().uuidString).json"))
        XCTAssertEqual(s.loadAll().issues.count, 1)
        XCTAssertEqual(s.loadAll().entries.count, 2)
    }

    func testCompactCurvesAndOutputKeys() {
        let dense = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 200)
        var mag = dense.map { _ in -20.0 }
        mag[3] = -.infinity
        let c = MeasurementHistoryEntry.Curve(response: FrequencyResponse(frequencies: dense, magnitudeDB: mag, phaseDeg: dense.map { _ in 0 }))
        XCTAssertNil(c.response.phaseDeg)
        XCTAssertLessThanOrEqual(Double(c.response.count), 48 * log2(1000) + 2)
        XCTAssertTrue(c.response.magnitudeDB.allSatisfy(\.isFinite))
        // Already-small curves are kept as they are.
        XCTAssertEqual(MeasurementHistoryEntry.Curve(response: curve()).response, curve())

        let a = HistoryOutput(deviceUID: "u1", deviceName: "Built-in", dataSource: "Headphones")
        let b = HistoryOutput(deviceUID: "u1", deviceName: "Built-in", dataSource: "headphones ")
        XCTAssertEqual(a.key, b.key)
        XCTAssertNotEqual(a.key, HistoryOutput(deviceUID: "u1", deviceName: "Built-in", dataSource: "Speakers").key)
        XCTAssertNotEqual(a.key, HistoryOutput(deviceUID: "u1", deviceName: "Built-in", dataSource: "Headphones", pair: ChannelPair(2, 3)).key)
        XCTAssertEqual(HistoryOutput(deviceName: "Desk").key, HistoryOutput(deviceName: " desk").key)
        XCTAssertTrue(a.matches(uid: "u1", name: nil))
        XCTAssertFalse(a.matches(uid: "u1", name: nil, dataSource: "Speakers"))
        XCTAssertEqual(HistoryOutput(match: .uid("u9", pair: ChannelPair(2, 3))).displayName, "u9, outputs 3–4")
        XCTAssertEqual(HistoryOutput.unknown.match, nil)
    }

    func testPruneKeepsNewestPerOutputAndRetires() throws {
        let s = store(cap: 3)
        let other = HistoryOutput(deviceUID: "uid-tv", deviceName: "TV")
        try s.save(entry(t0, output: other))
        var saved: [MeasurementHistoryEntry] = []
        var pruned: [UUID] = []
        for i in 0..<5 {
            let e = entry(t0.addingTimeInterval(Double(i) * 3600))
            saved.append(e)
            pruned += try s.save(e)
        }
        XCTAssertEqual(Set(pruned), Set(saved.prefix(2).map(\.id)), "the two oldest of that output")
        XCTAssertEqual(s.entries(forOutputKey: desk.key).map(\.id), saved.suffix(3).reversed().map(\.id))
        XCTAssertEqual(s.entries(forOutputKey: other.key).count, 1, "other outputs untouched")
        XCTAssertTrue(s.loadRetired().isSuperset(of: saved.prefix(2).flatMap { $0.curves.map(\.id) }))
        XCTAssertEqual(try s.prune(), [], "nothing over the cap")
    }

    func testDeleteGoesToTrashAndResolve() throws {
        let s = store()
        let a = entry(t0), b = entry(t0.addingTimeInterval(10))
        try s.save(a); try s.save(b)
        XCTAssertEqual(try s.resolve("latest").id, b.id)
        XCTAssertEqual(try s.resolve(String(a.id.uuidString.prefix(8)).lowercased()).id, a.id)
        XCTAssertThrowsError(try s.resolve("zzzz"))
        try s.delete(id: a.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: s.url(for: a.id).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("TestTrash/\(a.id.uuidString).json").path))
        XCTAssertThrowsError(try s.delete(id: a.id))
        try s.delete(id: b.id, permanently: true)
        XCTAssertTrue(s.loadAll().entries.isEmpty)
    }

    func testMigrationFromProfileSnapshotsReadsOnlyAndIsIdempotent() throws {
        let profiles = ProfileStore(directory: dir, trash: testTrash)
        // A measured single profile assigned to a device, a measured L/R profile assigned nowhere, an import.
        let single = try profiles.save(measuredProfile(raw: curve()))
        var lr = Profile(name: "Monitors L/R", kind: .speakers, measurements: [
            MeasurementSnapshot(label: "Left", date: t0, channel: .left, raw: curve(level: -19),
                                positions: [.init(spot: 1, label: "Centre", raw: curve()), .init(spot: 2, label: "Left", raw: curve())]),
            MeasurementSnapshot(label: "Right", date: t0, channel: .right, raw: curve(level: -21)),
        ], notes: "Fitted. Mic calibration: EMM-6 123.txt (inverted).", source: .measured)
        lr.unknownFields[Profile.measurementQualityFieldKey] = .object([
            "verdict": .number(1), "usableRange": .object(["lowerBound": .number(35), "upperBound": .number(17_000)]),
            "issues": .array([.object(["message": .string("Noisy below 40 Hz")])])])
        lr = try profiles.save(lr)
        let imported = try profiles.save(Profile(name: "AutoEq", kind: .headphones, measurements: [MeasurementSnapshot(raw: curve())],
                                                 source: .importedAutoEq))
        try profiles.updateAssignments { $0.assign(single.id, to: .uid("uid-desk")) }
        let before = try Data(contentsOf: profiles.url(for: single.id)), beforeLR = try Data(contentsOf: profiles.url(for: lr.id))

        let s = store()
        let added = try s.migrate(profiles: profiles.loadAll().profiles, assignments: profiles.loadAssignments().table)
        XCTAssertEqual(added.count, 2, "imports are not measurements")
        XCTAssertFalse(added.contains { $0.profileID == imported.id })
        let e1 = try XCTUnwrap(added.first { $0.profileID == single.id })
        XCTAssertEqual(e1.origin, .profile)
        XCTAssertEqual(e1.output.deviceUID, "uid-desk")
        XCTAssertEqual(e1.curves.map(\.id), single.measurements.map(\.id))
        XCTAssertEqual(e1.date, t0)
        let e2 = try XCTUnwrap(added.first { $0.profileID == lr.id })
        XCTAssertEqual(e2.output, .unknown)
        XCTAssertTrue(e2.isLeftRight)
        XCTAssertEqual(e2.positionCount, 2)
        XCTAssertEqual(e2.quality?.verdict, "warn")
        XCTAssertEqual(e2.quality?.usableRange, 35...17_000)
        XCTAssertEqual(e2.quality?.notes, ["Noisy below 40 Hz"])
        XCTAssertEqual(e2.micCalibration, "EMM-6 123.txt")
        XCTAssertTrue(e2.micCalibrationInverted)

        XCTAssertEqual(try Data(contentsOf: profiles.url(for: single.id)), before, "profiles are never rewritten")
        XCTAssertEqual(try Data(contentsOf: profiles.url(for: lr.id)), beforeLR)
        XCTAssertEqual(try s.migrate(profiles: profiles.loadAll().profiles, assignments: profiles.loadAssignments().table).count, 0,
                       "idempotent")
        // A deleted entry does not come back; an entry saved by the wizard (same snapshot ids) is not duplicated.
        try s.delete(id: e1.id)
        XCTAssertEqual(try s.migrate(profiles: profiles.loadAll().profiles, assignments: profiles.loadAssignments().table).count, 0)
        let fresh = try profiles.save(measuredProfile(raw: curve(level: -10)))
        try s.save(MeasurementHistoryEntry(profile: fresh, output: desk, origin: .wizard))
        XCTAssertEqual(try s.migrate(profiles: profiles.loadAll().profiles, assignments: profiles.loadAssignments().table).count, 0)
        XCTAssertEqual(s.loadAll().entries.count, 2)
    }

    // MARK: Drift

    func testDriftIgnoresLevelAndFlagsChangesInsideTheBand() throws {
        let ref = curve()
        // Pure level change: no drift.
        let louder = try XCTUnwrap(MeasurementDrift.compare(curve(level: -14), to: ref))
        XCTAssertEqual(louder.levelOffsetDB, 6, accuracy: 0.01)
        XCTAssertLessThan(louder.maxDeviationDB, 0.01)
        XCTAssertFalse(louder.exceedsThreshold)
        // A broad +6 dB bump at 80 Hz: drift, located near 80 Hz.
        let moved = curve(level: -17, bumps: [PEQFilter(kind: .peaking, frequency: 80, gainDB: 6, q: 2)])
        let c = try XCTUnwrap(MeasurementDrift.compare(moved, to: ref))
        XCTAssertTrue(c.exceedsThreshold)
        XCTAssertEqual(c.levelOffsetDB, 3, accuracy: 0.1, "only the 200 Hz–2 kHz mean is removed")
        XCTAssertEqual(c.maxDeviationFrequency, 80, accuracy: 15)
        XCTAssertGreaterThan(c.maxDeviationDB, 4)
        // A 2 dB change stays under the threshold.
        let small = try XCTUnwrap(MeasurementDrift.compare(curve(bumps: [PEQFilter(kind: .peaking, frequency: 80, gainDB: 2, q: 2)]), to: ref))
        XCTAssertFalse(small.exceedsThreshold)
        // A very narrow 6 dB spike is mostly smoothed away by the 1/3-octave smoothing.
        let spike = try XCTUnwrap(MeasurementDrift.compare(curve(bumps: [PEQFilter(kind: .peaking, frequency: 3000, gainDB: 6, q: 40)]), to: ref))
        XCTAssertLessThan(spike.maxDeviationDB, 3)
        // Outside the profile's corrected band (fit band 200 Hz–20 kHz) the 80 Hz bump doesn't count.
        let profile = measuredProfile(raw: ref, fmin: 300)
        XCTAssertEqual(MeasurementDrift.correctedBand(of: profile).lowerBound, 300)
        let r = try XCTUnwrap(MeasurementDrift.check([(nil, moved)], against: profile))
        XCTAssertFalse(r.exceedsThreshold)
        XCTAssertNil(r.driftNote)
        let wide = try XCTUnwrap(MeasurementDrift.check([(nil, moved)], against: measuredProfile(raw: ref)))
        XCTAssertTrue(wide.exceedsThreshold)
        XCTAssertEqual(wide.profileName, "Desk")
        XCTAssertTrue(wide.driftNote?.contains(MeasurementDrift.note) == true, wide.driftNote ?? "")
        // Disjoint ranges: nothing to compare.
        let hi = FrequencyResponse(frequencies: [5000, 10_000], magnitudeDB: [0, 0])
        let lo = FrequencyResponse(frequencies: [20, 100], magnitudeDB: [0, 0])
        XCTAssertNil(MeasurementDrift.compare(hi, to: lo))
    }

    func testDriftPerChannelAndEntryChecks() throws {
        let l = curve(), r = curve(level: -22)
        let snapL = MeasurementSnapshot(label: "L", date: t0, channel: .left, raw: l)
        let snapR = MeasurementSnapshot(label: "R", date: t0, channel: .right, raw: r)
        let p = Profile(name: "LR", measurements: [snapL, snapR], source: .measured,
                        fitRecipe: FitRecipe(mode: .separate, measurementIDs: [snapL.id, snapR.id]))
        // Right speaker moved, left unchanged: the report names the right channel.
        let movedR = curve(level: -22, bumps: [PEQFilter(kind: .peaking, frequency: 120, gainDB: 7, q: 2)])
        let rep = try XCTUnwrap(MeasurementDrift.check([(.left, l), (.right, movedR)], against: p))
        XCTAssertEqual(rep.channels.count, 2)
        XCTAssertEqual(rep.worst?.channel, .right)
        XCTAssertFalse(rep.channels[0].comparison.exceedsThreshold)
        XCTAssertTrue(rep.exceedsThreshold)
        // A together measurement against an L/R reference uses their average.
        let together = try XCTUnwrap(MeasurementDrift.check([(nil, curve(level: -21))], against: p))
        XCTAssertFalse(together.exceedsThreshold)
        // The profile's own measurement as an entry: no drift check at all.
        let own = MeasurementHistoryEntry(profile: p, output: desk, origin: .wizard)
        XCTAssertNil(MeasurementDrift.check(own, against: p))
        // Entry vs entry (B − A).
        var b = own; b.id = UUID()
        b.curves = [.init(channel: .left, response: l), .init(channel: .right, response: movedR)]
        let diff = MeasurementDrift.compare(b, to: own)
        XCTAssertEqual(diff.worst?.channel, .right)
        XCTAssertTrue(diff.summary.contains("(right)"), diff.summary)
        XCTAssertNotNil(MeasurementDrift.check(b, against: p))
    }

    // MARK: Use as a profile's measurement

    func testReplacingMeasurementKeepsRecipeAndDropsStaleFits() throws {
        let p = measuredProfile(raw: curve())
        XCTAssertFalse(p.targetFits.isEmpty)
        let e = entry(t0.addingTimeInterval(86_400), level: -15)
        let q = try p.replacingMeasurement(with: e)
        XCTAssertEqual(q.measurements.map(\.id), e.curves.map(\.id))
        XCTAssertEqual(q.fitRecipe?.measurementIDs, e.curves.map(\.id))
        XCTAssertEqual(q.fitRecipe?.config, p.fitRecipe?.config, "fit settings kept")
        XCTAssertEqual(q.fitRecipe?.usableRange, 30...18_000)
        XCTAssertTrue(q.targetFits.isEmpty)
        XCTAssertEqual(q.filters, p.filters, "EQ unchanged until the refit")
        XCTAssertEqual(try q.refitPlan().left, e.curves[0].response)
        // Channel mismatches are refused clearly.
        var lrEntry = e
        lrEntry.curves = [.init(channel: .left, response: curve()), .init(channel: .right, response: curve())]
        XCTAssertThrowsError(try p.replacingMeasurement(with: lrEntry)) { XCTAssertTrue("\($0)".contains("left and right")) }
        let snapL = MeasurementSnapshot(channel: .left, raw: curve()), snapR = MeasurementSnapshot(channel: .right, raw: curve())
        let lrProfile = Profile(name: "LR", measurements: [snapL, snapR], source: .measured,
                                fitRecipe: FitRecipe(mode: .linked, measurementIDs: [snapL.id, snapR.id]))
        XCTAssertThrowsError(try lrProfile.replacingMeasurement(with: e))
        XCTAssertEqual(try lrProfile.replacingMeasurement(with: lrEntry).fitRecipe?.measurementIDs, lrEntry.curves.map(\.id))
        XCTAssertThrowsError(try Profile(name: "Manual", filters: [PEQFilter(kind: .peaking, frequency: 1000, gainDB: 1, q: 1)])
            .replacingMeasurement(with: e))
    }
}

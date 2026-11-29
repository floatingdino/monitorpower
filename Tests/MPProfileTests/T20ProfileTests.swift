import Foundation
import MPCore
import XCTest
@testable import MPProfile

/// T20: trash-by-default delete, first-class attribution, REW per-channel export, AutoEq helpers.
final class T20ProfileTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws { dir = try makeTempDir() }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _urls: [URL] = []
        var urls: [URL] { lock.withLock { _urls } }
        func add(_ u: URL) { lock.withLock { _urls.append(u) } }
    }

    // MARK: delete → Trash

    func testDeleteUsesTheTrashHandlerByDefault() throws {
        let rec = Recorder()
        let store = ProfileStore(directory: dir, trash: { url in rec.add(url); try testTrash(url) })
        let p = try store.save(sampleProfile(name: "Desk"))
        try store.updateAssignments { $0.defaultProfileID = p.id }
        try store.delete(id: p.id)
        XCTAssertEqual(rec.urls, [store.url(for: p.id)])
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("TestTrash/\(p.id.uuidString).json").path),
                      "recoverable")
        XCTAssertTrue(store.loadAll().profiles.isEmpty)
        XCTAssertNil(store.loadAssignments().table.defaultProfileID)
    }

    func testDeletePermanentlyBypassesTheTrash() throws {
        let rec = Recorder()
        let store = ProfileStore(directory: dir, trash: { rec.add($0) })
        let p = try store.save(sampleProfile())
        try store.delete(id: p.id, permanently: true)
        XCTAssertEqual(rec.urls, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.url(for: p.id).path))
        XCTAssertThrowsError(try store.delete(id: p.id)) { XCTAssertEqual($0 as? ProfileStoreError, .profileNotFound(p.id)) }
    }

    func testFailingTrashLeavesEverythingInPlace() throws {
        struct Nope: Error {}
        let store = ProfileStore(directory: dir, trash: { _ in throw Nope() })
        let p = try store.save(sampleProfile())
        try store.updateAssignments { $0.defaultProfileID = p.id }
        let changes = Recorder()
        store.addObserver { _ in changes.add(URL(fileURLWithPath: "/x")) }
        XCTAssertThrowsError(try store.delete(id: p.id)) { XCTAssertTrue($0 is Nope) }
        XCTAssertEqual(try store.load(id: p.id).id, p.id)
        XCTAssertEqual(store.loadAssignments().table.defaultProfileID, p.id)
        XCTAssertEqual(changes.urls, [], "no change notification")
    }

    // MARK: attribution

    func attribution() -> AutoEqAttribution {
        AutoEqAttribution(model: "Acme Studio 100", source: "oratory1990", rig: nil, formFactor: .overEar,
                          repository: "jaakkopasanen/AutoEq", commit: AutoEqFixtures.shaA,
                          pageURL: "https://example.invalid/page", parametricEQURL: "https://example.invalid/peq",
                          retrievedAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    func testAttributionIsWrittenAsFirstClassField() throws {
        let p = Profile(name: "Phones", kind: .headphones, attribution: attribution())
        XCTAssertEqual(p.autoEqAttribution, p.attribution, "old accessor is an alias")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: ProfileJSON.encoder().encode(p)) as? [String: Any])
        XCTAssertNotNil(json["attribution"])
        XCTAssertNil(json[AutoEqAttribution.profileFieldKey])
        let back = try ProfileJSON.decoder().decode(Profile.self, from: ProfileJSON.encoder().encode(p))
        XCTAssertEqual(back, p)
        XCTAssertTrue(back.unknownFields.isEmpty)
        var q = back
        q.autoEqAttribution = nil
        XCTAssertNil(q.attribution)
    }

    func testPreT20AttributionInUnknownFieldsIsMigrated() throws {
        var old = Profile(name: "Phones", kind: .headphones)
        old.unknownFields[AutoEqAttribution.profileFieldKey] = try JSONValue(encoding: attribution())
        old.unknownFields["tags"] = .array([.string("x")])
        // Encode the way a pre-T20 build would (attribution only under the legacy key).
        let data = try ProfileJSON.encoder().encode(old)
        let legacyJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNotNil(legacyJSON[AutoEqAttribution.profileFieldKey])
        XCTAssertNil(legacyJSON["attribution"])

        let p = try ProfileJSON.decoder().decode(Profile.self, from: data)
        XCTAssertEqual(p.attribution, attribution())
        XCTAssertNil(p.unknownFields[AutoEqAttribution.profileFieldKey], "moved, not duplicated")
        XCTAssertEqual(p.unknownFields["tags"], .array([.string("x")]))
        let resaved = try XCTUnwrap(JSONSerialization.jsonObject(with: ProfileJSON.encoder().encode(p)) as? [String: Any])
        XCTAssertNotNil(resaved["attribution"])
        XCTAssertNil(resaved[AutoEqAttribution.profileFieldKey])

        // Through the store as well.
        let store = ProfileStore(directory: dir, trash: testTrash)
        try store.ensureProfilesDirectoryForTest()
        try data.write(to: store.url(for: old.id))
        XCTAssertEqual(try store.load(id: old.id).attribution, attribution())
    }

    func testUndecodableLegacyAttributionIsKeptVerbatim() throws {
        var old = Profile(name: "X")
        old.unknownFields[AutoEqAttribution.profileFieldKey] = .string("garbage")
        let p = try ProfileJSON.decoder().decode(Profile.self, from: ProfileJSON.encoder().encode(old))
        XCTAssertNil(p.attribution)
        XCTAssertEqual(p.unknownFields[AutoEqAttribution.profileFieldKey], .string("garbage"))
    }

    // MARK: REW per channel

    func testREWExportPerChannel() throws {
        let left = EQSettings(preampDB: -3, filters: [PEQFilter(kind: .peaking, frequency: 100, gainDB: -4, q: 2)])
        let right = EQSettings(preampDB: -2, filters: [PEQFilter(kind: .peaking, frequency: 250, gainDB: -3, q: 1.5),
                                                       PEQFilter(kind: .highShelf, frequency: 8000, gainDB: -2, q: 0.7)])
        var p = Profile(name: "Room")
        p.stereoEQ = StereoEQ(left: left, right: right)

        let parts = REWFilterCodec.exportPerChannel(p)
        XCTAssertEqual(parts.map(\.channel), [.left, .right])
        XCTAssertEqual(parts.map(\.fileSuffix), ["-L", "-R"])
        XCTAssertTrue(parts[0].text.contains("Room — Left"))
        XCTAssertTrue(parts[1].text.contains("Room — Right"))
        for (part, eq) in zip(parts, [left, right]) {
            let back = try REWFilterCodec.parse(part.text).eq.left
            XCTAssertEqual(back.preampDB, eq.preampDB, accuracy: 0.005)
            assertFiltersEqual(back.filters, eq.filters, freqTol: 0.5, gainTol: 0.005, qTol: 0.001)
        }

        let urls = try REWFilterCodec.writePerChannel(p, to: dir.appendingPathComponent("room.txt"))
        XCTAssertEqual(urls.map(\.lastPathComponent), ["room-L.txt", "room-R.txt"])
        XCTAssertEqual(try String(contentsOf: urls[1], encoding: .utf8), parts[1].text)

        // A linked profile stays one block / one file, identical to the single-channel export.
        let linked = Profile(name: "Linked", filters: left.filters, preampDB: left.preampDB)
        let one = REWFilterCodec.exportPerChannel(linked)
        XCTAssertEqual(one.map(\.channel), [nil])
        XCTAssertEqual(one[0].text, REWFilterCodec.export(linked))
        XCTAssertEqual(try REWFilterCodec.writePerChannel(linked, to: dir.appendingPathComponent("l.txt")).map(\.lastPathComponent),
                       ["l.txt"])
        XCTAssertEqual(REWFilterCodec.fileURL(URL(fileURLWithPath: "/a/b"), suffix: "-R").path, "/a/b-R")
    }

    // MARK: AutoEq helpers

    func index() throws -> AutoEqIndex {
        AutoEqIndex(commit: AutoEqFixtures.shaA, fetchedAt: Date(timeIntervalSince1970: 0), entries: try AutoEqFixtures.entries())
    }

    func testResolveModelName() throws {
        let idx = try index()
        guard case .exact(let e, let model) = idx.resolve(modelName: "acme studio 100") else {
            return XCTFail("\(idx.resolve(modelName: "acme studio 100"))")
        }
        XCTAssertEqual(model.name, "Acme Studio 100")
        XCTAssertEqual(e, model.preferred)
        XCTAssertEqual(idx.resolve(modelName: "Acme Studio 100", source: "CRINACLE").entry?.source, "crinacle")
        if case .sourceUnavailable(let m, let req) = idx.resolve(modelName: "Acme Studio 100", source: "Nobody") {
            XCTAssertEqual(m.name, "Acme Studio 100"); XCTAssertEqual(req, "Nobody")
        } else { XCTFail("expected sourceUnavailable") }
        if case .unique(let e2, _) = idx.resolve(modelName: "Foxtrot") {
            XCTAssertEqual(e2.name, "Foxtrot WH-900XM2")
        } else { XCTFail("expected unique") }
        if case .ambiguous(let ms) = idx.resolve(modelName: "Acme Studio") {
            XCTAssertGreaterThanOrEqual(ms.count, 2)
            XCTAssertTrue(ms.contains { $0.name == "Acme Studio 1000" })
        } else { XCTFail("expected ambiguous") }
        XCTAssertEqual(idx.resolve(modelName: "zzzz qqqq"), .notFound)
        XCTAssertNil(AutoEqResolution.notFound.entry)
    }

    func testFetchProfileWithWarningsKeepsWarnings() async throws {
        let entry = try AutoEqFixtures.entry("Bravo X-200 (ANC On)", source: "HypetheSonics")
        let t = FakeAutoEqTransport()
        let c = AutoEqCatalog(configuration: AutoEqFixtures.configuration(cache: dir), transport: t,
                              now: { Date(timeIntervalSince1970: 1_800_000_000) })
        t.set(c.rawURL(commit: AutoEqFixtures.shaA, entry: entry, file: "\(entry.fileStem) ParametricEQ.txt"),
              text: AutoEqFixtures.parametricEQ)
        // No CSV route: 404 → warning, still a profile.
        let idx = try index()
        let fetched = try await c.fetchProfileWithWarnings(for: entry, in: idx, name: "Mine")
        XCTAssertEqual(fetched.profile.name, "Mine")
        XCTAssertEqual(fetched.profile.attribution?.source, "HypetheSonics")
        XCTAssertTrue(fetched.warnings.contains { $0.contains("Measurement curves unavailable") }, "\(fetched.warnings)")
        XCTAssertEqual(fetched.warnings, fetched.result.warnings)
        let plain = try await c.fetchProfile(for: entry, in: idx)
        XCTAssertEqual(plain.filters, fetched.profile.filters)
        XCTAssertNoThrow(t.requests.allSatisfy { $0.url.host != nil })
    }
}

extension ProfileStore {
    func ensureProfilesDirectoryForTest() throws {
        try FileManager.default.createDirectory(at: profilesDirectory, withIntermediateDirectories: true)
    }
}

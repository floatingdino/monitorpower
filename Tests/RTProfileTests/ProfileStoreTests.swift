import XCTest
import RTCore
@testable import RTProfile

final class ProfileStoreTests: XCTestCase {
    var dir: URL!
    var store: ProfileStore!

    override func setUpWithError() throws {
        dir = try makeTempDir()
        store = ProfileStore(directory: dir, trash: testTrash)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testDefaultDirectoryIsApplicationSupportButNotCreatedByInit() {
        XCTAssertTrue(ProfileStore.defaultDirectory.path.hasSuffix("Library/Application Support/Roomtone"))
        _ = ProfileStore(directory: dir.appendingPathComponent("never"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("never").path))
    }

    func testLegacyDirectoryIsTheOldNameBesideTheDefault() {
        XCTAssertTrue(ProfileStore.legacyDirectory.path.hasSuffix("Library/Application Support/MonitorPower"))
    }

    func testLegacyDirectoryMovesOnceAndNeverOverwrites() throws {
        let fm = FileManager.default
        let legacy = dir.appendingPathComponent("MonitorPower", isDirectory: true)
        let current = dir.appendingPathComponent("Roomtone", isDirectory: true)
        // Nothing to move.
        XCTAssertFalse(ProfileStore.migrateLegacyDirectoryIfNeeded(from: legacy, to: current))
        // Old data, no new folder: moved with its contents.
        try fm.createDirectory(at: legacy.appendingPathComponent("Profiles"), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: legacy.appendingPathComponent("Profiles/a.json"))
        XCTAssertTrue(ProfileStore.migrateLegacyDirectoryIfNeeded(from: legacy, to: current))
        XCTAssertFalse(fm.fileExists(atPath: legacy.path))
        XCTAssertEqual(try Data(contentsOf: current.appendingPathComponent("Profiles/a.json")), Data("old".utf8))
        // Both exist: left alone.
        try fm.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: legacy.appendingPathComponent("b.json"))
        XCTAssertFalse(ProfileStore.migrateLegacyDirectoryIfNeeded(from: legacy, to: current))
        XCTAssertTrue(fm.fileExists(atPath: legacy.appendingPathComponent("b.json").path))
        XCTAssertFalse(fm.fileExists(atPath: current.appendingPathComponent("b.json").path))
    }

    /// Repeated loads skip the decode, but another process's edits (atomic, in place, or with the old modification date
    /// put back) and deletions are always seen.
    func testCachedLoadsFollowEditsOnDisk() throws {
        let saved = try store.save(sampleProfile(name: "First"))
        let url = store.url(for: saved.id)
        XCTAssertEqual(try store.load(id: saved.id).name, "First")

        let other = ProfileStore(directory: dir, trash: testTrash)
        try other.rename(id: saved.id, to: "Other")
        XCTAssertEqual(try store.load(id: saved.id).name, "Other")
        XCTAssertEqual(store.loadAll().profiles.map(\.name), ["Other"])

        // Same length, same inode, modification date restored.
        let date = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
        let text = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "Other", with: "Third")
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        XCTAssertEqual(try store.load(id: saved.id).name, "Third")

        try Data("{".utf8).write(to: url)
        XCTAssertThrowsError(try store.load(id: saved.id))
        XCTAssertEqual(store.loadAll().issues.count, 1)

        XCTAssertNil(store.loadAssignments().table.defaultProfileID)
        try other.updateAssignments { $0.defaultProfileID = saved.id }
        XCTAssertEqual(store.loadAssignments().table.defaultProfileID, saved.id)
        XCTAssertEqual(store.loadAssignments().table.defaultProfileID, saved.id)
        try FileManager.default.removeItem(at: store.assignmentsURL)
        XCTAssertEqual(store.loadAssignments().table, AssignmentTable())
        try FileManager.default.removeItem(at: url)
        XCTAssertThrowsError(try store.load(id: saved.id)) { XCTAssertEqual($0 as? ProfileStoreError, .profileNotFound(saved.id)) }
    }

    /// The app resolves the active profile on every engine status (once a second): that must cost a file stat, not a
    /// JSON decode.
    func testRepeatedLoadCost() throws {
        let saved = try store.save(sampleProfile(name: "Speakers"))
        func perCall(_ n: Int, _ body: () throws -> Void) rethrows -> Double {
            let t0 = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<n { try body() }
            return Double(DispatchTime.now().uptimeNanoseconds - t0) / Double(n) / 1000
        }
        let decode = try perCall(20) { _ = try ProfileStore.decodeProfile(at: store.url(for: saved.id)) }
        _ = try store.load(id: saved.id)
        let cached = try perCall(200) { _ = try store.load(id: saved.id) }
        let bytes = try Data(contentsOf: store.url(for: saved.id)).count
        print(String(format: "[perf] profile load (%d bytes): %.0f µs decoded, %.1f µs cached", bytes, decode, cached))
        XCTAssertLessThan(cached, decode)
    }

    func testEmptyStore() {
        let (p, issues) = store.loadAll()
        XCTAssertEqual(p, []); XCTAssertEqual(issues, [])
        XCTAssertEqual(store.loadAssignments().table, AssignmentTable())
        XCTAssertNil(store.loadAssignments().issue)
    }

    func testSaveLoadListDelete() throws {
        let fixed = Date(timeIntervalSince1970: 1_800_000_000)
        store = ProfileStore(directory: dir, now: { fixed }, trash: testTrash)
        let a = try store.save(sampleProfile(name: "B speakers"))
        XCTAssertEqual(a.modifiedAt, fixed)
        let b = try store.save(sampleProfile(name: "a phones"))
        XCTAssertEqual(try store.load(id: a.id), a)
        XCTAssertEqual(store.loadAll().profiles.map(\.name), ["a phones", "B speakers"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("Profiles/\(a.id.uuidString).json").path))
        try store.delete(id: b.id)
        XCTAssertEqual(store.loadAll().profiles.map(\.id), [a.id])
        XCTAssertThrowsError(try store.load(id: b.id)) { XCTAssertEqual($0 as? ProfileStoreError, .profileNotFound(b.id)) }
        XCTAssertThrowsError(try store.delete(id: b.id))
    }

    func testDuplicateAndRename() throws {
        let a = try store.save(sampleProfile(name: "Desk"))
        let d = try store.duplicate(id: a.id)
        XCTAssertNotEqual(d.id, a.id)
        XCTAssertEqual(d.name, "Desk copy")
        XCTAssertEqual(d.filters, a.filters)
        let r = try store.rename(id: a.id, to: "Desk v2")
        XCTAssertEqual(try store.load(id: a.id).name, "Desk v2")
        XCTAssertEqual(r.id, a.id)
        XCTAssertEqual(store.loadAll().profiles.count, 2)
    }

    func testCorruptAndForeignFilesAreSkippedAndReported() throws {
        let good = try store.save(sampleProfile())
        let profiles = dir.appendingPathComponent("Profiles")
        try Data("{ not json".utf8).write(to: profiles.appendingPathComponent("broken.json"))
        try Data(#"{"name": "no id"}"#.utf8).write(to: profiles.appendingPathComponent("noid.json"))
        try Data().write(to: profiles.appendingPathComponent("empty.json"))
        try Data("ignore me".utf8).write(to: profiles.appendingPathComponent("readme.txt"))
        // Same id in a second file → duplicate reported.
        try FileManager.default.copyItem(at: store.url(for: good.id), to: profiles.appendingPathComponent("zz-dup.json"))

        let (loaded, issues) = store.loadAll()
        XCTAssertEqual(loaded.map(\.id), [good.id])
        XCTAssertEqual(Set(issues.map { $0.url.lastPathComponent }), ["broken.json", "noid.json", "empty.json", "zz-dup.json"])
        XCTAssertTrue(issues.first { $0.url.lastPathComponent == "noid.json" }!.message.contains("id"))
    }

    func testLoadOfCorruptProfileThrowsUnreadable() throws {
        let id = UUID()
        try FileManager.default.createDirectory(at: store.profilesDirectory, withIntermediateDirectories: true)
        try Data("garbage".utf8).write(to: store.url(for: id))
        XCTAssertThrowsError(try store.load(id: id)) { e in
            guard case .unreadable? = e as? ProfileStoreError else { return XCTFail("\(e)") }
        }
    }

    func testAssignmentsPersistAndDeleteCleansReferences() throws {
        let p = try store.save(sampleProfile())
        try store.updateAssignments { t in
            t.assign(p.id, to: .uid("BuiltIn", dataSource: "Headphones"))
            t.defaultProfileID = p.id
        }
        let fresh = ProfileStore(directory: dir, trash: testTrash)
        XCTAssertEqual(fresh.loadAssignments().table.resolveProfileID(uid: "BuiltIn", name: nil, dataSource: "Headphones"), p.id)
        XCTAssertEqual(fresh.resolveProfile(uid: "BuiltIn", name: nil, dataSource: "Headphones")?.id, p.id)
        try store.delete(id: p.id)
        let t = store.loadAssignments().table
        XCTAssertNil(t.defaultProfileID)
        XCTAssertEqual(t.assignments, [])
    }

    func testCorruptAssignmentsReportedAndMovedAsideOnWrite() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("[[[".utf8).write(to: store.assignmentsURL)
        let (t, issue) = store.loadAssignments()
        XCTAssertEqual(t, AssignmentTable())
        XCTAssertNotNil(issue)
        try store.updateAssignments { $0.globalBypass = true }
        XCTAssertTrue(store.loadAssignments().table.globalBypass)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(names.contains { $0.hasPrefix("assignments.corrupt-") }, "\(names)")
    }

    func testConcurrentSavesNeverCorrupt() throws {
        let shared = sampleProfile(name: "shared")
        let distinct = (0..<40).map { sampleProfile(name: "p\($0)") }
        let s = store!
        DispatchQueue.concurrentPerform(iterations: 120) { i in
            if i % 3 == 0 {
                var p = shared; p.notes = "writer \(i)"
                _ = try? s.save(p)
            } else if i % 3 == 1 {
                _ = try? s.save(distinct[i % distinct.count])
            } else {
                _ = s.loadAll()
                _ = try? s.updateAssignments { $0.assign(UUID(), to: .uid("dev\(i % 5)")) }
            }
        }
        // A second store instance (separate lock, like another process) writing at the same time.
        let other = ProfileStore(directory: dir, trash: testTrash)
        DispatchQueue.concurrentPerform(iterations: 40) { i in
            var p = shared; p.notes = "other \(i)"
            _ = try? (i % 2 == 0 ? s : other).save(p)
        }
        let (loaded, issues) = store.loadAll()
        XCTAssertEqual(issues, [])
        XCTAssertEqual(loaded.count, 41)
        XCTAssertNil(store.loadAssignments().issue)
        XCTAssertEqual(store.loadAssignments().table.assignments.count, 5)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: store.profilesDirectory.path)
            .filter { !$0.hasSuffix(".json") }
        XCTAssertEqual(leftovers, [], "no temp files left behind")
    }

    func testChangeCallbacksAndAsyncStream() async throws {
        let box = ChangeBox()
        let token = store.addObserver { box.append($0) }
        let stream = store.changes()
        let p = try store.save(sampleProfile())
        try store.saveAssignments(AssignmentTable(defaultProfileID: p.id))
        try store.delete(id: p.id)
        store.removeObserver(token)
        _ = try store.save(sampleProfile())

        XCTAssertEqual(box.items, [.profileSaved(p.id), .assignmentsChanged, .profileDeleted(p.id), .assignmentsChanged])
        var received: [ProfileStoreChange] = []
        for await c in stream {
            received.append(c)
            if received.count == 5 { break }
        }
        XCTAssertEqual(Array(received.prefix(4)), box.items)
    }
}

final class ChangeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _items: [ProfileStoreChange] = []
    func append(_ c: ProfileStoreChange) { lock.lock(); _items.append(c); lock.unlock() }
    var items: [ProfileStoreChange] { lock.lock(); defer { lock.unlock() }; return _items }
}

import MPCore
import MPEngine
import MPProfile
import XCTest

final class ProfileResolverTests: XCTestCase {
    private var dir: URL!
    private var store: ProfileStore!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("MPEngineTests-\(UUID().uuidString)")
        store = ProfileStore(directory: dir)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testResolvesByUIDDataSourceAndDefault() throws {
        let speakers = try store.save(Profile(name: "Monitors", filters: TestProfiles.speakers.filters, preampDB: -6))
        let phones = try store.save(Profile(name: "Phones", kind: .headphones, filters: TestProfiles.headphonesRight.filters))
        let fallback = try store.save(Profile(name: "Default"))
        var table = AssignmentTable(defaultProfileID: fallback.id)
        table.assign(speakers.id, to: .uid("scarlett-uid"))
        table.assign(phones.id, to: .uid("BuiltInSpeakerDevice", dataSource: "Headphones"))
        table.setBypassed(true, for: .name("TV"))
        try store.saveAssignments(table)
        let r = ProfileResolver(store: store)

        XCTAssertEqual(r.resolve(.init(uid: "scarlett-uid", name: "Scarlett 2i4", dataSource: nil)).profile?.id, speakers.id)
        let hp = r.resolve(.init(uid: "BuiltInSpeakerDevice", name: "MacBook Pro Speakers", dataSource: "headphones"))
        XCTAssertEqual(hp.profile?.id, phones.id)
        XCTAssertEqual(hp.reason, .rule(.uidAndDataSource))
        let internalSpk = r.resolve(.init(uid: "BuiltInSpeakerDevice", name: "MacBook Pro Speakers", dataSource: "Internal Speakers"))
        XCTAssertEqual(internalSpk.profile?.id, fallback.id)
        XCTAssertEqual(internalSpk.reason, .globalDefault)
        let tv = r.resolve(.init(uid: "hdmi", name: "TV", dataSource: nil))
        XCTAssertTrue(tv.bypassed)
        XCTAssertNil(tv.profile)
    }

    func testMissingProfileRunsFlatAndReportsProblem() throws {
        var table = AssignmentTable()
        table.assign(UUID(), to: .uid("dev"))
        try store.saveAssignments(table)
        let d = ProfileResolver(store: store).resolve(.init(uid: "dev", name: nil, dataSource: nil))
        XCTAssertNil(d.profile)
        XCTAssertNotNil(d.problem)
    }

    func testApplyDrivesEngineRendererWithoutAudio() throws {
        let p = try store.save(Profile(name: "Monitors", filters: TestProfiles.speakers.filters, preampDB: -6,
                                       channelOverrides: ChannelOverrides(right: TestProfiles.headphonesRight)))
        var table = AssignmentTable()
        table.assign(p.id, to: .uid("wing"))
        table.setBypassed(true, for: .uid("x32"))
        try store.saveAssignments(table)
        let engine = CorrectionEngine()       // never started: no audio I/O
        let resolver = ProfileResolver(store: store)
        let seen = Locked<[ProfileResolver.Decision]>([])
        resolver.addDecisionHandler { d in seen.mutate { $0.append(d) } }

        try resolver.apply(for: .init(uid: "wing", name: "Wing Simulator", dataSource: nil), to: engine)
        XCTAssertEqual(engine.renderer.activeProfileID, p.id)
        XCTAssertEqual(engine.renderer.channelSettings, [p.eq(for: .left), p.eq(for: .right)])
        XCTAssertFalse(engine.status.bypassed)

        try resolver.apply(for: .init(uid: "x32", name: "X32 Simulator", dataSource: nil), to: engine)
        XCTAssertTrue(engine.status.bypassed, "assignment bypass reaches the renderer")
        XCTAssertNil(engine.status.activeProfileID)
        XCTAssertEqual(seen.value.count, 2)
        XCTAssertEqual(resolver.lastDecision?.output.uid, "x32")

        // attach/detach install and remove the provider without touching audio.
        resolver.attach(to: engine)
        resolver.detach()
    }
}

final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T { lock.withLock { v } }
    func mutate(_ f: (inout T) -> Void) { lock.withLock { f(&v) } }
}

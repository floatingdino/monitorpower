import MPCore
import MPEngine
import MPProfile
import XCTest

/// T35: the resolver's render transform composes tone trims above the engine; the renderer (main pair and lanes)
/// plays the effective program and the level-matched bypass follows it; display resolution stays the stored profile.
final class T35ToneTrimEngineTests: XCTestCase {
    private var dir: URL!
    private var store: ProfileStore!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("MPEngineTests-\(UUID().uuidString)")
        store = ProfileStore(directory: dir)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private let headroom = ToneTrimComposer.steadyStateHeadroom()

    func testRenderTransformReachesRendererPairsAndLevelMatch() throws {
        var p = Profile(name: "Monitors", filters: TestProfiles.speakers.filters, preampDB: -6)
        p.trims = ToneTrims(bassDB: 4, trebleDB: 2)
        p = try store.save(p)
        var table = AssignmentTable()
        table.assign(p.id, to: .uid("wing"))
        table.assign(p.id, to: DeviceMatch(deviceUID: "wing", deviceName: nil, pair: ChannelPair(channels: [2, 3])!))
        try store.saveAssignments(table)
        let out = ProfileResolver.Output(uid: "wing", name: "Wing Simulator", dataSource: nil, outputChannels: 8)

        let engine = CorrectionEngine()       // never started: no audio I/O
        let resolver = ProfileResolver(store: store)
        try resolver.apply(for: out, to: engine)
        XCTAssertEqual(engine.renderer.channelSettings.first, p.baseEQ, "no transform: as stored")
        let plainLevel = engine.renderer.bypassLevelDB

        let calls = Locked(0)
        resolver.renderTransform = { [headroom] in calls.mutate { $0 += 1 }; return $0.applyingTrims(headroom: headroom) }
        try resolver.apply(for: out, to: engine)
        let eff = p.applyingTrims(headroom: headroom)
        XCTAssertEqual(engine.renderer.activeProfileID, p.id, "identity kept")
        XCTAssertEqual(engine.renderer.channelSettings.first, eff.baseEQ)
        XCTAssertEqual(engine.renderer.channelSettings[0].filters.suffix(2).map(\.kind), [.lowShelf, .highShelf])
        let expectedLevel = EQRenderer.levelMatchDB(eff.baseEQ, sampleRate: engine.renderer.sampleRate)
        XCTAssertEqual(engine.renderer.bypassLevelDB[0], expectedLevel, accuracy: 1e-9, "matched bypass follows the effective program")
        XCTAssertNotEqual(engine.renderer.bypassLevelDB[0], plainLevel[0], accuracy: 0.01)
        XCTAssertGreaterThan(calls.value, 0)

        // Additional pairs get the effective profile too; display resolution does not.
        let lane = try XCTUnwrap(resolver.pairSettings(out).first { $0.channels == [2, 3] })
        XCTAssertEqual(lane.profile?.stereoEQ, eff.stereoEQ)
        XCTAssertEqual(resolver.resolve(out).profile, p)
        XCTAssertEqual(resolver.resolve(out).profile?.trims, p.trims)
        XCTAssertEqual(resolver.renderProfile(nil), nil)

        // Zero trims through the same transform: bit-identical program.
        p.trims = .zero
        p = try store.save(p)
        try resolver.apply(for: out, to: engine)
        XCTAssertEqual(engine.renderer.channelSettings.first, p.baseEQ, "zero trims: bit-identical program")
    }
}

import Foundation
import MPEngine
import MPProfile
import XCTest
@testable import MPAppKit

/// T31: the level-matched bypass setting (persisted, default on) reaches the engine and the menu label.
@MainActor
final class T31LevelMatchedBypassAppTests: XCTestCase {
    /// Records `setLevelMatchedBypass` calls; everything else is inert.
    final class RecordingEngine: EngineControlling, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [Bool] = []
        var calls: [Bool] { lock.withLock { _calls } }
        func setLevelMatchedBypass(_ on: Bool) { lock.withLock { _calls.append(on) } }
        func start() throws {}
        func stop() {}
        var bypass = false
        func attach(resolver: ProfileResolver) {}
        func audition(_ eq: StereoEQ?, profileID: UUID?) throws {}
        func endAudition() {}
        var status: EngineStatus { .stopped }
        func statusUpdates() -> AsyncStream<EngineStatus> { AsyncStream { $0.yield(.stopped) } }
    }

    func testSettingDefaultsOnAndDecodesFromOldFiles() throws {
        XCTAssertTrue(AppSettings().levelMatchedBypass)
        let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"schemaVersion":1,"engineEnabled":true}"#.utf8))
        XCTAssertTrue(old.levelMatchedBypass, "files written before T31 get the default")
        var s = AppSettings(); s.levelMatchedBypass = false
        let round = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        XCTAssertFalse(round.levelMatchedBypass)
    }

    func testModelPersistsAndPlumbsToEngine() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let engine = RecordingEngine()
        var env = h.environment
        env.engine = engine
        let app = AppModel(environment: env)
        XCTAssertTrue(app.levelMatchedBypass)
        XCTAssertEqual(engine.calls, [true], "the persisted choice is applied at init")
        XCTAssertEqual(app.bypassLabel, "Bypass (level-matched)")

        app.setLevelMatchedBypass(false)
        XCTAssertFalse(app.levelMatchedBypass)
        XCTAssertEqual(engine.calls, [true, false])
        XCTAssertFalse(app.settings.settings.levelMatchedBypass)
        XCTAssertEqual(app.bypassLabel, "Bypass (compare with uncorrected)")

        let engine2 = RecordingEngine()
        var env2 = h.environment
        env2.engine = engine2
        let reopened = AppModel(environment: env2)
        XCTAssertFalse(reopened.levelMatchedBypass, "persisted")
        XCTAssertEqual(engine2.calls, [false])
    }

    /// The live service maps the setting onto `CorrectionEngine.bypassMode` (no I/O is started).
    func testLiveEngineMapsToBypassMode() {
        let live = LiveCorrectionEngine(configuration: .init(output: .device(uid: "none"), source: .processes(pids: [], deviceUID: nil)))
        XCTAssertEqual(live.engine.bypassMode, .levelMatched)
        XCTAssertTrue(live.status.levelMatchedBypass)
        live.setLevelMatchedBypass(false)
        XCTAssertEqual(live.engine.bypassMode, .bitTransparent)
        XCTAssertFalse(live.status.levelMatchedBypass)
        XCTAssertEqual(live.status.bypassGainDB, 0)
        live.setLevelMatchedBypass(true)
        try? live.engine.apply(profile: Profile(name: "P", filters: [], preampDB: -7))
        XCTAssertEqual(live.status.bypassGainDB, -7, accuracy: 1e-9)
    }
}

import CoreAudio
import Foundation
import MPAudio
import MPCore
import MPEngine
import MPProfile
import XCTest

/// Engine behaviour that needs no tap I/O (safety guards, state, profile plumbing).
final class CorrectionEngineOfflineTests: XCTestCase {

    func testRefusesPhysicalOutputWithoutOptIn() throws {
        guard let physical = (try AudioDevice.outputs()).first(where: { !$0.isVirtual && !$0.isAggregate && !$0.isHidden }) else {
            throw XCTSkip("no physical output device present")
        }
        let engine = CorrectionEngine(configuration: .init(output: .device(uid: physical.uid),
                                                           source: .processes(pids: [getpid()], deviceUID: nil)))
        XCTAssertThrowsError(try engine.start()) { e in
            XCTAssertEqual(e as? CorrectionEngineError, .physicalOutputNotAllowed(uid: physical.uid, name: physical.name))
        }
        XCTAssertEqual(engine.status.phase, .failed(.physicalOutputNotAllowed(uid: physical.uid, name: physical.name)))
        engine.stop()
        XCTAssertEqual(engine.status.phase, .stopped)
    }

    func testMutingSourceRequiresProductMode() {
        for mute in [SystemAudioTap.MuteBehavior.muted, .mutedWhenTapped] {
            let engine = CorrectionEngine(configuration: .init(output: .device(uid: "WingSimulator_Device_UID"),
                                                               source: .global(mute: mute)))
            XCTAssertThrowsError(try engine.start()) { e in
                guard case .invalidConfiguration = e as? CorrectionEngineError else { return XCTFail("\(e)") }
            }
        }
    }

    func testAbsentFixedDeviceWaitsInsteadOfFailing() throws {
        let engine = CorrectionEngine(configuration: .init(output: .device(uid: "com.monitorpower.no-such-device"),
                                                           source: .processes(pids: [getpid()], deviceUID: nil)))
        try engine.start()
        XCTAssertEqual(engine.status.phase, .waitingForDevice)
        XCTAssertNil(engine.status.output)
        engine.stop()
        XCTAssertEqual(engine.status.phase, .stopped)
    }

    func testApplyBypassAndStatusStream() async throws {
        let engine = CorrectionEngine()
        let p = Profile(name: "x", filters: TestProfiles.speakers.filters, preampDB: -6)
        var it = engine.statusUpdates().makeAsyncIterator()
        _ = await it.next()                    // initial snapshot
        try engine.apply(profile: p)
        let s1 = await it.next()
        XCTAssertEqual(s1?.activeProfileID, p.id)
        engine.bypass = true
        let s2 = await it.next()
        XCTAssertEqual(s2?.bypassed, true)
        XCTAssertTrue(engine.bypass)
        engine.bypass = false
        try engine.apply(profile: p, assignmentBypassed: true)
        XCTAssertTrue(engine.status.bypassed, "assignment bypass alone bypasses")
        XCTAssertEqual(engine.status.phase, .stopped)
        XCTAssertEqual(engine.renderer.latencyFrames, 0)
    }

    func testErrorDescriptionsArePrecise() {
        let e = CorrectionEngineError.systemAudioPermissionMissing(status: "notDetermined", waitedSeconds: 2)
        XCTAssertTrue(e.description.contains("System Audio Recording"))
        XCTAssertTrue(e.description.contains("notDetermined"))
    }
}

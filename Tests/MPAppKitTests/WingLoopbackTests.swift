import Foundation
import MPAudio
import MPCurves
import XCTest
@testable import MPAppKit

/// Optional real-I/O check of the wizard's level and measurement steps on the virtual Wing
/// Simulator (loops output N → input N inside the driver; nothing reaches a physical device).
/// Skipped when the simulator isn't installed. Uses the real `LiveAudioRunner`/`PlayRecordSession`,
/// whose physical-output guard stays on (the device must report a virtual transport).
@MainActor
final class WingLoopbackTests: XCTestCase {
    func testWizardLevelCheckAndSweepOnWingSimulator() async throws {
        let live = LiveDeviceProvider()
        guard let wing = live.devices().first(where: { $0.name.localizedCaseInsensitiveContains("Wing Simulator") }) else {
            throw XCTSkip("Wing Simulator not installed")
        }
        try XCTSkipUnless(wing.isVirtual && wing.inputChannels > 0 && wing.outputChannels > 0, "Wing Simulator is not a virtual loopback")
        guard AudioPermissions.microphone() == .authorized else { throw XCTSkip("Microphone permission not granted to the test host") }

        let h = try Harness(devices: [wing]); defer { h.cleanup() }
        var env = h.environment
        env.audio = LiveAudioRunner()
        let app = AppModel(environment: env)
        await app.launch()
        let w = app.makeWizard()
        w.outputUID = wing.uid
        w.outputChannels = [0]
        w.inputUID = wing.uid
        w.inputChannel = 0
        w.targetID = TargetCurve.flat.id
        w.sweepDuration = 3
        XCTAssertTrue(w.canLeaveSetup, "\(w.setupProblems)")

        await w.playLevelCheck()
        let reading = try XCTUnwrap(w.lastReading, "\(String(describing: w.error))")
        XCTAssertEqual(reading.peakDBFS, -40, accuracy: 1.5, "bit-exact loopback at −40 dBFS")
        XCTAssertTrue(reading.allowsProceed, "\(reading.verdict)")   // −40 dBFS sits on the low/good boundary

        await w.measureNextPosition()
        let outcome = try XCTUnwrap(w.outcome, "\(String(describing: w.error))")
        XCTAssertTrue(outcome.isUsable, outcome.headline)
        let r = outcome.response.smoothed(octaveFraction: 3)
        let lo = r.magnitude(at: 100) ?? 0, mid = r.magnitude(at: 1000) ?? 0, hi = r.magnitude(at: 10_000) ?? 0
        XCTAssertEqual(lo, mid, accuracy: 0.5)
        XCTAssertEqual(hi, mid, accuracy: 0.5)
    }
}

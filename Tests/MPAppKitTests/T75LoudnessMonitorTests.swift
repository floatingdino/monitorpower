import Foundation
import MPEngine
import XCTest
@testable import MPAppKit

/// T75: loudness (LUFS) in the app's engine status and the output monitor (T76 adds the true peak).
final class T75LoudnessMonitorTests: XCTestCase {
    func testEngineStatusCarriesLoudness() {
        var s = CorrectionEngine.Status(phase: .running, sampleRate: 48_000,
                                        outputLevel: .init(peakDBFS: [-6, -7], rmsDBFS: [-20, -21]))
        var e = EngineStatus(s)
        XCTAssertNil(e.outputLoudness)
        XCTAssertNil(e.outputTruePeakDBTP, "not measured: the needle falls back to the sample peak")
        s.outputLoudness = OutputLoudness(momentaryLUFS: -17, shortTermLUFS: -18, integratedLUFS: -19, integrationSeconds: 42)
        s.outputLevel?.truePeakDBTP = [-5.2, -6.4]
        e = EngineStatus(s)
        XCTAssertEqual(e.outputLoudness?.integratedLUFS, -19)
        XCTAssertEqual(e.outputLoudness?.momentaryLUFS, -17)
        XCTAssertEqual(e.outputTruePeakDBTP, -5.2)
        XCTAssertEqual(e.outputRMSDBFS, -20, "RMS kept for other consumers")
    }

    @MainActor
    func testResetGoesToTheEngine() async throws {
        let env = try Harness()
        defer { env.cleanup() }
        let app = await env.makeApp()
        let fake = env.engine
        XCTAssertEqual(fake.loudnessResets, 0)
        app.resetOutputLoudness()
        app.resetOutputLoudness()
        XCTAssertEqual(fake.loudnessResets, 2)
        InertEngine().resetOutputLoudness()   // protocol default
    }

    func testMeterReadingShowsMomentaryAndIntegrated() {
        var s = EngineStatus(phase: .running, outputPeakDBFS: -4, outputRMSDBFS: -20)
        var r = MeterReading(status: s, peakHoldDB: -3, limiting: false, limitedEarlier: false)
        XCTAssertNil(r.momentaryDB, "no loudness: no solid bar (RMS is not shown as loudness)")
        XCTAssertNil(r.integratedDB)
        XCTAssertEqual(MeterReading.number(r.integratedDB), "—")
        XCTAssertTrue(r.loudnessHelp.contains("nothing measured yet"))
        s.outputLoudness = OutputLoudness(momentaryLUFS: -15.24, shortTermLUFS: -16, integratedLUFS: -16.86, integrationSeconds: 125)
        r = MeterReading(status: s, peakHoldDB: -3, limiting: false, limitedEarlier: false)
        XCTAssertEqual(r.momentaryDB, -15.24)
        XCTAssertEqual(MeterReading.number(r.integratedDB), "−16.9")
        XCTAssertTrue(r.loudnessHelp.contains("−16.9 LUFS over the last 2 min 5 s"), r.loudnessHelp)
        XCTAssertTrue(r.loudnessHelp.contains("Click to reset"))
        // LUFS share the meter's dB scale.
        XCTAssertEqual(MeterScale.fraction(r.momentaryDB), MeterScale.fraction(-15.24))
    }
}

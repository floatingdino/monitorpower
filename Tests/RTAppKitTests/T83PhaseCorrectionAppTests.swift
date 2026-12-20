import Foundation
import RTCore
import RTCurves
import RTEngine
import RTMeasure
import RTProfile
import XCTest
@testable import RTAppKit

/// T83: the wizard's phase-correction option — off by default, refusal reasons shown and nothing saved, a fitted
/// correction from positions that share an all-pass, engine status mapping.
@MainActor
final class T83PhaseCorrectionAppTests: XCTestCase {
    private let clean = FakeAudioRunner.Behaviour.loopback(gainDB: 20, noiseDBFS: -90, roomMode: nil)

    private func measuredWizard(_ h: Harness, positions: Int) async -> MeasurementWizardModel {
        let app = await h.makeApp()
        let w = app.makeWizard()
        w.outputUID = Devices.virtualLoop.uid
        w.outputChannels = [0]
        w.inputUID = Devices.virtualLoop.uid
        w.inputChannel = 0
        w.targetID = TargetCurve.flat.id
        w.sweepDuration = 3
        w.positions = positions
        await w.playLevelCheck()
        for _ in 0..<positions { await w.measureNextPosition() }
        return w
    }

    func testOffByDefaultAndNothingIsSaved() async throws {
        let h = try Harness(audio: clean); defer { h.cleanup() }
        let w = await measuredWizard(h, positions: 3)
        XCTAssertFalse(w.phaseCorrectionEnabled)
        await w.runFit()
        XCTAssertNotNil(w.fit)
        XCTAssertNil(w.phaseCorrectionStatus)
        w.saveProfile()
        XCTAssertNil(try XCTUnwrap(w.savedProfile).phaseCorrection)
    }

    func testRefusalIsShownAndTheProfileHasNoCorrection() async throws {
        let h = try Harness(audio: clean); defer { h.cleanup() }
        // One position: cannot tell the speaker from the room.
        let one = await measuredWizard(h, positions: 1)
        one.phaseCorrectionEnabled = true
        await one.runFit()
        guard case .refused(let why)? = one.phaseCorrectionStatus else { return XCTFail("\(String(describing: one.phaseCorrectionStatus))") }
        XCTAssertTrue(why.contains("at least 3 microphone positions"), why)
        XCTAssertTrue(one.phaseCorrectionStatus?.text.hasPrefix("Phase correction left out. ") ?? false)
        one.saveProfile()
        XCTAssertNil(try XCTUnwrap(one.savedProfile).phaseCorrection)

        // Three positions of a loopback (a pure delay): nothing to correct.
        let three = await measuredWizard(h, positions: 3)
        three.phaseCorrectionEnabled = true
        await three.runFit()
        guard case .refused(let none)? = three.phaseCorrectionStatus else { return XCTFail("\(String(describing: three.phaseCorrectionStatus))") }
        XCTAssertTrue(none.contains("not needed"), none)
        three.saveProfile()
        XCTAssertNotNil(three.savedProfile)
        XCTAssertNil(three.savedProfile?.phaseCorrection)
        // Switching the option invalidates the saved state (like a re-fit) and off clears the status.
        three.phaseCorrectionEnabled = false
        XCTAssertNil(three.savedProfile)
        XCTAssertNil(three.phaseCorrectionStatus)
    }

    /// Positions that share a 100 Hz all-pass (synthetic phase on real measured positions) fit a correction; a
    /// moving-mic capture of the same data is refused.
    func testFitsFromPositionsThatShareAnAllPass() async throws {
        let h = try Harness(audio: clean); defer { h.cleanup() }
        let w = await measuredWizard(h, positions: 3)
        var outcome = try XCTUnwrap(w.outcome)
        let peaks = [PEQFilter(kind: .peaking, frequency: 62, gainDB: 5, q: 6), PEQFilter(kind: .peaking, frequency: 71, gainDB: -6, q: 5),
                     PEQFilter(kind: .peaking, frequency: 130, gainDB: -3, q: 5)]
        for i in outcome.positions.indices {
            let f = outcome.positions[i].uncalibrated.frequencies
            let filters = [PEQFilter(kind: .highPass, frequency: 45, gainDB: 0, q: 0.54),
                           PEQFilter(kind: .highPass, frequency: 45, gainDB: 0, q: 1.31), peaks[i]]
            var mag: [Double] = [], ph: [Double] = []
            for hz in f {
                let hr = FilterCascade.complexResponse(filters: filters, at: hz, sampleRate: 48_000)
                let x = hz / 100
                mag.append(20 * log10(max(hr.magnitude, 1e-12)))
                ph.append(FrequencyResponse.wrapPhase(hr.phase * 180 / .pi - 2 * atan2(x / 0.7071, 1 - x * x) * 180 / .pi))
            }
            outcome.positions[i].uncalibrated = FrequencyResponse(frequencies: f, magnitudeDB: mag, phaseDeg: ph)
            outcome.positions[i].quality.usableRange = 20...20_000
        }
        let status = WizardPhaseFit.fit(left: outcome, right: nil)
        let pc = try XCTUnwrap(status.correction, status.text)
        XCTAssertTrue(pc.isActive)
        XCTAssertLessThanOrEqual(pc.latencyMS, 20)
        XCTAssertEqual(pc.positions, 3)
        XCTAssertTrue(status.text.contains("ms of latency"), status.text)
        // Left/right needs both sides.
        var single = outcome
        single.positions = [outcome.positions[0]]
        guard case .refused(let why) = WizardPhaseFit.fit(left: outcome, right: single) else { return XCTFail() }
        XCTAssertTrue(why.hasPrefix("Right speaker: "), why)
        // Moving-mic data has no phase to use.
        var moving = outcome
        moving.movingMic = MovingMicSummary(seconds: 30, frames: 40, reference: .generated)
        guard case .refused(let mm) = WizardPhaseFit.fit(left: moving, right: nil) else { return XCTFail() }
        XCTAssertTrue(mm.contains("magnitude only"), mm)
    }

    func testEngineStatusCarriesPhaseLatency() {
        var s = CorrectionEngine.Status(phase: .running, sampleRate: 48_000,
                                        latency: .init(ioDeltaFrames: 512, bufferFrames: 512, rendererFrames: 576, phaseFrames: 576))
        let e = EngineStatus(s)
        XCTAssertEqual(e.phaseLatencyFrames, 576)
        XCTAssertEqual(e.addedLatencyFrames, 1_088)
        s.latency = nil
        s.phaseCorrectionSkipped = "phase correction is not applied above 96 kHz (running at 192.0 kHz)"
        XCTAssertEqual(EngineStatus(s).phaseCorrectionNote, s.phaseCorrectionSkipped)
    }
}

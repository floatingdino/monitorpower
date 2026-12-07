import Foundation
import MPCore
import MPCurves
import MPFit
import MPMeasure
import MPProfile
import XCTest
@testable import MPAppKit

@MainActor
final class WizardTests: XCTestCase {
    /// Wizard on the virtual loop device (no physical-output confirmation needed).
    func makeVirtualWizard(_ h: Harness, target: String = TargetCurve.flat.id) async -> (AppModel, MeasurementWizardModel) {
        let app = await h.makeApp()
        let w = app.makeWizard()
        w.outputUID = Devices.virtualLoop.uid
        w.outputChannels = [0]
        w.inputUID = Devices.virtualLoop.uid
        w.inputChannel = 0
        w.targetID = target
        w.sweepDuration = 3
        return (app, w)
    }

    // MARK: Setup refusals

    func testPhysicalOutputRequiresConfirmationAndNothingPlays() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let w = app.makeWizard()
        w.outputUID = Devices.speakers.uid
        w.inputUID = Devices.speakers.uid
        XCTAssertTrue(w.outputIsPhysical)
        XCTAssertFalse(w.physicalOutputConfirmed, "confirmation never defaults to on")
        XCTAssertEqual(w.setupProblems, [.physicalOutputNotConfirmed(deviceName: Devices.speakers.name)])
        XCTAssertFalse(w.canLeaveSetup)
        w.goTo(.levelCheck)
        XCTAssertEqual(w.step, .setup)
        XCTAssertNotNil(w.error)

        await w.playLevelCheck()
        XCTAssertEqual(h.audio.callCount, 0, "refused before any audio")
        XCTAssertTrue(w.error?.message.contains("real output") == true)

        w.physicalOutputConfirmed = true
        XCTAssertTrue(w.canLeaveSetup)
        await w.playLevelCheck()
        XCTAssertEqual(h.audio.callCount, 1)
        XCTAssertEqual(h.audio.requests[0].allowPhysicalOutput, true)

        // Switching the output device clears the confirmation.
        w.outputUID = Devices.builtInSpeakers.uid
        XCTAssertFalse(w.physicalOutputConfirmed)
    }

    func testVirtualOutputNeverSetsAllowPhysical() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (_, w) = await makeVirtualWizard(h)
        await w.playLevelCheck()
        XCTAssertEqual(h.audio.requests.first?.allowPhysicalOutput, false)
    }

    func testSampleRateMismatchBlocks() async throws {
        let h = try Harness(devices: [Devices.virtualLoop, Devices.otherRateMic]); defer { h.cleanup() }
        let app = await h.makeApp()
        let w = app.makeWizard()
        w.outputUID = Devices.virtualLoop.uid
        w.inputUID = Devices.otherRateMic.uid
        XCTAssertEqual(w.setupProblems, [.sampleRateMismatch(output: 48_000, input: 44_100)])
        await w.playLevelCheck()
        XCTAssertEqual(h.audio.callCount, 0)
    }

    func testMicrophoneDeniedRefuses() async throws {
        var h = try Harness(); defer { h.cleanup() }
        h.permissions = FakePermissions(mic: .denied, grantOnRequest: false)
        let (_, w) = await makeVirtualWizard(h)
        await w.playLevelCheck()
        XCTAssertEqual(h.audio.callCount, 0)
        XCTAssertEqual(w.error?.recovery, .openMicrophoneSettings)
    }

    func testSafeModeBlocksPlayback() async throws {
        let h = try Harness(safeMode: true); defer { h.cleanup() }
        let (_, w) = await makeVirtualWizard(h)
        await w.playLevelCheck()
        XCTAssertEqual(h.audio.callCount, 0)
        XCTAssertTrue(w.error?.message.contains("Safe mode") == true)
    }

    // MARK: Level ceilings

    func testLevelStartsQuietAndCeilingRaisesInStepsToHardMax() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (_, w) = await makeVirtualWizard(h)
        XCTAssertEqual(w.levelDBFS, -40)
        XCTAssertEqual(w.ceilingDBFS, -40)
        XCTAssertFalse(w.canRaiseLevel, "level can't exceed the ceiling")
        w.raiseLevel()
        XCTAssertEqual(w.levelDBFS, -40)

        var ceilings: [Double] = []
        while w.canRaiseCeiling { w.raiseCeiling(); ceilings.append(w.ceilingDBFS) }
        XCTAssertEqual(ceilings, [-34, -28, -22, -16, -10, -6])
        XCTAssertEqual(w.levelDBFS, -40, "raising the ceiling doesn't change the level")

        while w.canRaiseLevel { w.raiseLevel() }
        XCTAssertEqual(w.levelDBFS, -6)
        w.raiseLevel(); w.raiseCeiling()
        XCTAssertEqual(w.levelDBFS, -6)
        XCTAssertEqual(w.ceilingDBFS, -6)

        await w.playLevelCheck()
        XCTAssertEqual(h.audio.requests.last?.maxOutputGainDB, -6)
        XCTAssertLessThanOrEqual(h.audio.signals.last!.map(abs).max()!, Float(pow(10, -6.0 / 20)) + 1e-4)
    }

    func testRequestCeilingEqualsCurrentLevel() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (_, w) = await makeVirtualWizard(h)
        w.raiseCeiling()
        w.raiseLevel(); w.raiseLevel()   // −34
        await w.playLevelCheck()
        XCTAssertEqual(h.audio.requests.last?.maxOutputGainDB, -34)
        XCTAssertEqual(w.lastReading?.levelDBFS, -34)
    }

    func testAudioSafetyPureRules() {
        XCTAssertEqual(AudioSafety.raisedCeiling(-10), -6)
        XCTAssertEqual(AudioSafety.raisedLevel(-8, ceiling: 0), -6, "hard max wins over a bogus ceiling")
        XCTAssertEqual(AudioSafety.sessionCeiling(level: -3, ceiling: -3), -6)
        XCTAssertEqual(AudioSafety.loweredLevel(-79), -80)
    }

    // MARK: Level check verdicts

    func testClippingBlocksMeasurement() async throws {
        let h = try Harness(audio: .clipping); defer { h.cleanup() }
        let (_, w) = await makeVirtualWizard(h)
        w.goTo(.levelCheck)
        await w.playLevelCheck()
        XCTAssertEqual(w.lastReading?.verdict, .clipping)
        XCTAssertEqual(w.levelRefusal, .inputClipping)
        XCTAssertFalse(w.canStartMeasuring)
        await w.measureNextPosition()
        XCTAssertEqual(h.audio.callCount, 1, "no sweep after a clipping level check")
        XCTAssertEqual(w.step, .levelCheck)
        XCTAssertNotNil(w.error)
    }

    func testSilentInputBlocks() async throws {
        let h = try Harness(audio: .noiseOnly(dBFS: -95)); defer { h.cleanup() }
        let (_, w) = await makeVirtualWizard(h)
        await w.playLevelCheck()
        XCTAssertEqual(w.lastReading?.verdict, .noSignal)
        XCTAssertEqual(w.levelRefusal, .noInputSignal)
    }

    func testLowLevelWarnsButAllows() async throws {
        let h = try Harness(audio: .loopback(gainDB: -15, noiseDBFS: -100, roomMode: nil)); defer { h.cleanup() }
        let (_, w) = await makeVirtualWizard(h)
        await w.playLevelCheck()     // −40 − 15 ≈ −55 dBFS peak
        XCTAssertEqual(w.lastReading?.verdict, .low)
        XCTAssertNil(w.levelRefusal)
        XCTAssertTrue(w.canStartMeasuring)
    }

    func testChangingLevelRequiresNewCheck() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (_, w) = await makeVirtualWizard(h)
        await w.playLevelCheck()
        XCTAssertTrue(w.canStartMeasuring)
        w.lowerLevel()
        XCTAssertFalse(w.readingIsCurrent)
        XCTAssertEqual(w.levelRefusal, .levelNotChecked)
        w.inputChannel = 1
        XCTAssertNil(w.lastReading, "changing the signal path drops the reading")
    }

    func testLevelReadingThresholds() {
        let quiet = [Float](repeating: 0.0001, count: 100)
        XCTAssertEqual(LevelReading.evaluate(recording: quiet, levelDBFS: -40).verdict, .noSignal)
        XCTAssertEqual(LevelReading.evaluate(recording: [0.1, -0.1], levelDBFS: -40).verdict, .good)
        XCTAssertEqual(LevelReading.evaluate(recording: [0.7], levelDBFS: -40).verdict, .hot)
        XCTAssertEqual(LevelReading.evaluate(recording: [0.1], loopback: [1.0], levelDBFS: -40).verdict, .clipping,
                       "a clipping loopback channel blocks too")
    }

    // MARK: Full flow

    func testFullFlowMeasureFitSaveAssignVerify() async throws {
        let mode = PEQFilter(kind: .peaking, frequency: 120, gainDB: 8, q: 4)
        let h = try Harness(audio: .loopback(gainDB: 20, noiseDBFS: -85, roomMode: mode)); defer { h.cleanup() }
        let (app, w) = await makeVirtualWizard(h)
        w.goTo(.levelCheck)
        XCTAssertEqual(w.step, .levelCheck)
        await w.playLevelCheck()
        XCTAssertEqual(w.lastReading?.verdict, .good, "\(String(describing: w.lastReading))")
        await w.measureNextPosition()
        XCTAssertNil(w.error, "\(String(describing: w.error))")
        XCTAssertEqual(w.step, .result)
        let outcome = try XCTUnwrap(w.outcome)
        XCTAssertTrue(outcome.isUsable, outcome.headline)
        let usable = try XCTUnwrap(outcome.usableRange)
        XCTAssertNotNil(w.resultPlot)
        XCTAssertFalse(outcome.details.isEmpty)

        await w.runFit()
        let fit = try XCTUnwrap(w.fit)
        XCTAssertEqual(w.step, .fit)
        XCTAssertGreaterThanOrEqual(fit.bandMin, usable.lowerBound - 1e-6, "fit band clamped to usable range (D3)")
        XCTAssertLessThanOrEqual(fit.bandMax, usable.upperBound + 1e-6)
        XCTAssertLessThan(fit.after.rmsDB, fit.before.rmsDB)
        XCTAssertTrue(fit.filters.contains { abs($0.frequency - 120) < 30 && $0.gainDB < -3 }, "\(fit.filters)")
        XCTAssertNotNil(w.fitPlot)

        w.profileName = "Loop test"
        w.saveProfile()
        let saved = try XCTUnwrap(w.savedProfile)
        XCTAssertEqual(w.step, .save)
        XCTAssertEqual(app.profiles.map(\.id), [saved.id])
        XCTAssertEqual(saved.source, .measured)
        XCTAssertEqual(saved.targetID, TargetCurve.flat.id)
        XCTAssertEqual(saved.measurements.count, 1)
        let rule = try XCTUnwrap(app.assignments.assignments.first)
        XCTAssertEqual(rule.match.deviceUID, Devices.virtualLoop.uid)
        XCTAssertEqual(rule.profileID, saved.id)

        await w.runVerification()
        let v = try XCTUnwrap(w.verification, "\(String(describing: w.error))")
        XCTAssertEqual(w.step, .verify)
        XCTAssertTrue(v.pass, "verification bands: \(v.bands)")
        XCTAssertLessThan(v.predictionRMSDB ?? 99, 1.0)
        // The verification signal is the corrected sweep at the same peak level.
        let sig = h.audio.signals.last!
        XCTAssertEqual(Double(20 * log10(sig.map(abs).max()!)), w.levelDBFS, accuracy: 0.05)
        XCTAssertNotNil(w.verificationPlot)
    }

    func testUnusableMeasurementRefusesFit() async throws {
        // Loud noise passes the level check but there is no sweep in the recording.
        let h = try Harness(audio: .noiseOnly(dBFS: -20)); defer { h.cleanup() }
        let (app, w) = await makeVirtualWizard(h)
        await w.playLevelCheck()
        XCTAssertTrue(w.lastReading?.allowsProceed == true)
        await w.measureNextPosition()
        let outcome = try XCTUnwrap(w.outcome, "\(String(describing: w.error))")
        XCTAssertFalse(outcome.isUsable)
        XCTAssertTrue(outcome.headline.hasPrefix("Not usable"))
        w.goTo(.fit)
        XCTAssertEqual(w.step, .result)
        await w.runFit()
        XCTAssertNil(w.fit)
        XCTAssertEqual(w.error?.recovery, .measureAgain)
        w.saveProfile()
        XCTAssertTrue(app.profiles.isEmpty)
        w.measureAgain()
        XCTAssertEqual(w.step, .levelCheck)
        XCTAssertNil(w.outcome)
    }

    func testMultiPositionAveraging() async throws {
        let h = try Harness(audio: .loopback(gainDB: 20, noiseDBFS: -85, roomMode: nil)); defer { h.cleanup() }
        let (_, w) = await makeVirtualWizard(h)
        w.positions = 2
        await w.playLevelCheck()
        await w.measureNextPosition()
        XCTAssertEqual(w.step, .measure, "prompts for the next position")
        XCTAssertEqual(w.nextPosition, 2)
        XCTAssertEqual(w.outcome?.positions.count, 1, "T34: the running average is available after each position")
        await w.measureNextPosition()
        XCTAssertEqual(w.step, .measure, "T34: several positions stay on Measure for redo/drop")
        w.continueToResult()
        XCTAssertEqual(w.step, .result)
        XCTAssertEqual(w.outcome?.positions.count, 2)
        XCTAssertEqual(h.audio.callCount, 3)
    }

    func testLoopbackChannelGivesAcousticDelay() async throws {
        let h = try Harness(audio: .loopback(gainDB: 20, noiseDBFS: -85, roomMode: nil)); defer { h.cleanup() }
        let (_, w) = await makeVirtualWizard(h)
        w.loopbackChannel = 1
        await w.playLevelCheck()
        XCTAssertEqual(h.audio.requests.last?.inputChannels, [0, 1])
        await w.measureNextPosition()
        XCTAssertEqual(w.outcome?.positions.first?.acousticDelaySamples, 48)
        XCTAssertTrue(w.outcome?.details.contains { $0.contains("loopback") } == true)
    }

    func testFitBandClampingCanBeDisabled() {
        let usable: ClosedRange<Double> = 69...18_000
        let on = WizardAnalysis.fitConfig(preset: .room, maxFilters: 8, maxBoostDB: 3, sampleRate: 48_000,
                                          usableRange: usable, clampToUsable: true)
        XCTAssertEqual(on.fmin, 69); XCTAssertEqual(on.fmax, 18_000); XCTAssertEqual(on.maxFilters, 8)
        let off = WizardAnalysis.fitConfig(preset: .room, maxFilters: 8, maxBoostDB: 3, sampleRate: 48_000,
                                           usableRange: usable, clampToUsable: false)
        XCTAssertEqual(off.fmin, FitConfig.room.fmin); XCTAssertEqual(off.fmax, FitConfig.room.fmax)
        // T77: the wizard's tilt switch adds the tilt kind to the preset.
        XCTAssertFalse(off.allowedKinds.contains(.tilt))
        let tilt = WizardAnalysis.fitConfig(preset: .room, maxFilters: 8, maxBoostDB: 3, sampleRate: 48_000,
                                            usableRange: usable, clampToUsable: false, allowTilt: true)
        XCTAssertEqual(tilt.allowedKinds, [.peaking, .tilt])
        // Empty overlap leaves the config alone.
        let c = WizardAnalysis.clampBand(FitConfig.headphone, to: 17_000...20_000)
        XCTAssertEqual(c.fmax, FitConfig.headphone.fmax)
        let hp = WizardAnalysis.fitConfig(preset: .headphone, maxFilters: 10, maxBoostDB: 6, sampleRate: 44_100,
                                          usableRange: nil, clampToUsable: true)
        XCTAssertLessThanOrEqual(hp.fmax, 44_100 / 2 * 0.95)
    }

    func testTargetChoiceSetsPresetAndParametricControls() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (_, w) = await makeVirtualWizard(h, target: TargetCurve.harmanInRoom.id)
        XCTAssertTrue(w.isParametricRoomTarget)
        XCTAssertEqual(w.preset, .room)
        XCTAssertEqual(w.effectiveTarget?.id, TargetCurve.harmanInRoom.id)
        w.roomBassShelfDB = 6
        XCTAssertEqual(w.effectiveTarget?.id, "room.custom")
        XCTAssertEqual(w.effectiveTarget?.level(at: 20) ?? 0, 6 / (1 + 0.04) + (-0.8 * log2(20.0 / 1000)), accuracy: 0.01)
        w.targetID = "headphone.harman-oe-2018"
        XCTAssertEqual(w.preset, .headphone)
        XCTAssertEqual(w.profileKind, .headphones)
        XCTAssertFalse(w.isParametricRoomTarget)
    }

    func testMicCalibrationRememberedPerInput() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (app, w) = await makeVirtualWizard(h)
        let calURL = h.root.appendingPathComponent("umik 90deg.txt")
        try "\"Sens Factor =-1.23dB, SERNO: 7000001\"\n20 -1.0\n1000 0\n20000 2.0\n".write(to: calURL, atomically: true, encoding: .utf8)
        w.importMicCal(from: calURL)
        XCTAssertNil(w.error)
        let id = try XCTUnwrap(w.micCalID)
        XCTAssertEqual(app.settings.settings.micCalibrationByInputUID[Devices.virtualLoop.uid], id)

        let w2 = app.makeWizard()
        w2.inputUID = Devices.speakers.uid
        XCTAssertNil(w2.micCalID)
        w2.inputUID = Devices.virtualLoop.uid
        XCTAssertEqual(w2.micCalID, id, "remembered for that input")
    }
}

import Foundation
import MPAudio
import MPCore
import MPCurves
import MPEngine
import MPFit
import MPMeasure
import MPProfile
import XCTest
@testable import MPAppKit

/// T23: longer sweeps/repeats, 1 dB level steps, suggested settings, separate left/right calibration,
/// mic-cal invert, verify "not assessed" bands, the virtual-output guard and the AutoEq refit.
@MainActor
final class T23WizardTests: XCTestCase {
    func makeWizard(_ h: Harness) async -> (AppModel, MeasurementWizardModel) {
        let app = await h.makeApp()
        let w = app.makeWizard()
        w.outputUID = Devices.virtualLoop.uid
        w.outputChannels = [0]
        w.inputUID = Devices.virtualLoop.uid
        w.inputChannel = 0
        w.targetID = TargetCurve.flat.id
        w.sweepDuration = 3
        return (app, w)
    }

    // MARK: Level steps

    func testFineLevelStepsReachMinus12AndKeepTheLimits() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (_, w) = await makeWizard(h)
        w.fineLevelSteps = true
        XCTAssertEqual(w.levelStepDB, 1)
        w.raiseLevel()
        XCTAssertEqual(w.levelDBFS, -40, "still capped by the −40 ceiling")
        while w.ceilingDBFS < -10 { w.raiseCeiling() }
        XCTAssertEqual(w.ceilingDBFS, -10)
        while w.levelDBFS < -12 { w.raiseLevel() }
        XCTAssertEqual(w.levelDBFS, -12, "1 dB steps can select −12 exactly")
        w.raiseLevel(); w.raiseLevel(); w.raiseLevel()
        XCTAssertEqual(w.levelDBFS, -10, "never above the ceiling")
        w.raiseCeiling(); while w.canRaiseLevel { w.raiseLevel() }
        XCTAssertEqual(w.levelDBFS, -6, "hard maximum unchanged")
        w.fineLevelSteps = false
        w.lowerLevel()
        XCTAssertEqual(w.levelDBFS, -9)
        await w.playLevelCheck()
        XCTAssertEqual(h.audio.requests.last?.maxOutputGainDB, -9)
    }

    func testAudioSafetyStepRules() {
        XCTAssertEqual(AudioSafety.raisedLevel(-13, ceiling: -10, step: 1), -12)
        XCTAssertEqual(AudioSafety.raisedLevel(-7, ceiling: 0, step: 1), -6, "hard max wins")
        XCTAssertEqual(AudioSafety.raisedLevel(-40, ceiling: -6, step: 50), -37, "step can't exceed 3 dB")
        XCTAssertEqual(AudioSafety.loweredLevel(-12, step: 1), -13)
        XCTAssertEqual(AudioSafety.loweredLevel(-80, step: 1), -80)
    }

    // MARK: Sweep length, repeats, estimated time

    func testRepeatsAndLengthReachThePlayedSignalAndAreRemembered() async throws {
        let h = try Harness(audio: .loopback(gainDB: 20, noiseDBFS: -85, roomMode: nil)); defer { h.cleanup() }
        let (app, w) = await makeWizard(h)
        XCTAssertEqual(WizardAnalysis.sweepDurations, [3, 6, 12, 20, 30])
        XCTAssertEqual(WizardAnalysis.sweepRepeatRange, 1...8)
        w.sweepRepeats = 3
        let onePass = w.estimatedTotalSeconds  // 0.5 lead + 3 × ~3.15 s (synchronised) + 2 × 1 s gaps + 1 s trail + 0.5 s tail
        XCTAssertEqual(onePass, 13.45, accuracy: 0.05)
        XCTAssertTrue(w.estimatedTimeText.contains("3 × 3 s"), w.estimatedTimeText)
        w.positions = 2
        XCTAssertEqual(w.estimatedTotalSeconds, 2 * onePass, accuracy: 1e-9)
        XCTAssertTrue(w.estimatedTimeText.contains("27 s"), w.estimatedTimeText)
        w.positions = 1
        await w.playLevelCheck()
        await w.measureNextPosition()
        XCTAssertNil(w.error, "\(String(describing: w.error))")
        let sig = try XCTUnwrap(h.audio.signals.last)
        let expected = WizardAnalysis.sweepConfig(sampleRate: 48_000, levelDBFS: w.levelDBFS, duration: 3, repeats: 3)
        XCTAssertEqual(sig.count, LogSweep(config: expected).playback.count)
        XCTAssertEqual(Double(sig.count) / 48_000 + 0.5, w.estimatedTotalSeconds, accuracy: 0.01, "estimate matches the real playback")
        XCTAssertEqual(w.outcome?.sweep, SweepSettings(duration: 3, repeats: 3))
        XCTAssertEqual(app.settings.settings.sweepRepeats, 3)
        XCTAssertEqual(app.makeWizard().sweepRepeats, 3, "remembered")
        // 30 s is selectable and passes through to the sweep config.
        XCTAssertEqual(WizardAnalysis.sweepConfig(sampleRate: 48_000, levelDBFS: -20, duration: 30, repeats: 8).duration, 30)
    }

    func testCheapestSettingsReachingAnEnergy() {
        // 7× the energy of a 3 s sweep = 21: 12 s × 2 beats 30 s × 1 and 6 s × 4 in playback time.
        let (s, ok) = WizardAnalysis.cheapestSettings(reaching: 21)
        XCTAssertTrue(ok)
        XCTAssertEqual(s, SweepSettings(duration: 12, repeats: 2))
        XCTAssertEqual(WizardAnalysis.cheapestSettings(reaching: 20).settings, SweepSettings(duration: 20, repeats: 1))
        let (big, reaches) = WizardAnalysis.cheapestSettings(reaching: 1000)
        XCTAssertFalse(reaches)
        XCTAssertEqual(big, SweepSettings(duration: 30, repeats: 8))
        XCTAssertEqual(SweepSettings(duration: 12, repeats: 2).label, "2 × 12 s")
    }

    func testSuggestedSettingsFromAMarginalMeasurement() async throws {
        // Low level into noise: bass bands are marginal/unreliable and the analyser recommends more energy.
        let h = try Harness(audio: .loopback(gainDB: 8, noiseDBFS: -62, roomMode: nil)); defer { h.cleanup() }
        let (app, w) = await makeWizard(h)
        await w.playLevelCheck()
        await w.measureNextPosition()
        let o = try XCTUnwrap(w.outcome, "\(String(describing: w.error))")
        guard let s = w.suggestedSweep else {
            return XCTFail("expected a recommendation; verdict \(o.verdict), recs \(o.positions.compactMap(\.quality.recommendation))")
        }
        XCTAssertGreaterThan(s.settings.energy, 3)
        XCTAssertFalse(s.bands.isEmpty)
        let level = w.levelDBFS, ceiling = w.ceilingDBFS, calls = h.audio.callCount
        w.applySuggestedSettings()
        XCTAssertEqual(w.sweepDuration, s.settings.duration)
        XCTAssertEqual(w.sweepRepeats, s.settings.repeats)
        XCTAssertEqual(w.step, .levelCheck)
        XCTAssertNil(w.outcome)
        XCTAssertEqual(w.levelDBFS, level, "the level is never changed by a suggestion")
        XCTAssertEqual(w.ceilingDBFS, ceiling)
        XCTAssertEqual(h.audio.callCount, calls, "nothing plays")
        XCTAssertEqual(app.settings.settings.sweepRepeats, s.settings.repeats)
    }

    func testNoSuggestionForACleanMeasurement() async throws {
        let h = try Harness(audio: .loopback(gainDB: 20, noiseDBFS: -110, roomMode: nil)); defer { h.cleanup() }
        let (_, w) = await makeWizard(h)
        await w.playLevelCheck()
        await w.measureNextPosition()
        XCTAssertEqual(w.outcome?.verdict, .pass)
        XCTAssertNil(w.suggestedSweep)
    }

    // MARK: Left/right

    func configureLeftRight(_ w: MeasurementWizardModel) {
        w.calibrationMode = .leftRight
        w.leftSpeakerChannel = 0
        w.rightSpeakerChannel = 1
        w.loopbackOutputChannel = 2
        w.loopbackChannel = 1
    }

    func testLeftRightMeasuresEachSpeakerAloneFitsAndSavesPerChannel() async throws {
        let h = try Harness(audio: .loopback(gainDB: 20, noiseDBFS: -90, roomMode: nil)); defer { h.cleanup() }
        h.audio.speakers = [0: (0, PEQFilter(kind: .peaking, frequency: 120, gainDB: 8, q: 4)),
                            1: (-2, PEQFilter(kind: .peaking, frequency: 220, gainDB: 7, q: 4))]
        let (app, w) = await makeWizard(h)
        configureLeftRight(w)
        XCTAssertEqual(w.sweepPasses, [[0, 2], [1, 2]])
        XCTAssertEqual(w.levelCheckChannels, [0, 1, 2])
        XCTAssertTrue(w.estimatedTimeText.contains("left + right"), w.estimatedTimeText)
        XCTAssertTrue(w.setupProblems.isEmpty, "\(w.setupProblems)")
        await w.playLevelCheck()
        XCTAssertEqual(h.audio.requests.last?.outputChannels, [0, 1, 2], "level check plays both speakers (+ loopback)")
        await w.measureNextPosition()
        XCTAssertNil(w.error, "\(String(describing: w.error))")
        XCTAssertEqual(h.audio.requests.suffix(2).map(\.outputChannels), [[0, 2], [1, 2]], "one speaker at a time")
        XCTAssertEqual(w.step, .result)
        let l = try XCTUnwrap(w.outcome), r = try XCTUnwrap(w.rightOutcome)
        XCTAssertTrue(l.isUsable && r.isUsable)
        XCTAssertEqual(l.positions.first?.acousticDelaySamples, 48, "loopback reference works")
        XCTAssertEqual(w.resultPlot?.traces.map(\.label), ["Left", "Right", "Target"])

        await w.runFit()
        let st = try XCTUnwrap(w.stereoFit)
        XCTAssertEqual(st.mode, .separate)
        XCTAssertTrue(st.left.filters.contains { abs($0.frequency - 120) < 30 && $0.gainDB < -3 }, "\(st.left.filters)")
        XCTAssertTrue(st.right.filters.contains { abs($0.frequency - 220) < 50 && $0.gainDB < -3 }, "\(st.right.filters)")
        XCTAssertEqual(st.measuredLevelDifferenceDB, 2, accuracy: 0.5)
        XCTAssertGreaterThan(st.leftTrimDB, 1)
        XCTAssertTrue(w.levelMatchSummary?.contains("left channel is turned down") == true, w.levelMatchSummary ?? "")
        XCTAssertNotNil(w.fitPlot)

        w.profileName = "Desk L/R"
        w.saveProfile()
        let saved = try XCTUnwrap(w.savedProfile)
        XCTAssertFalse(saved.isStereoLinked)
        XCTAssertEqual(saved.eq(for: .left).filters, st.left.filters)
        XCTAssertEqual(saved.eq(for: .right).filters, st.right.filters)
        XCTAssertEqual(saved.eq(for: .left).preampDB, st.leftPreampDB)
        XCTAssertEqual(saved.eq(for: .right).preampDB, st.rightPreampDB)
        XCTAssertEqual(saved.measurements.map(\.channel), [.left, .right])
        XCTAssertEqual(app.profiles.first?.id, saved.id)

        let before = h.audio.callCount
        await w.runVerification()
        XCTAssertEqual(h.audio.callCount, before + 2)
        XCTAssertEqual(h.audio.requests.suffix(2).map(\.outputChannels), [[0, 2], [1, 2]])
        let vl = try XCTUnwrap(w.verification), vr = try XCTUnwrap(w.rightVerification)
        XCTAssertTrue(vl.pass, "\(vl.bands)")
        XCTAssertTrue(vr.pass, "\(vr.bands)")
        XCTAssertNotNil(w.rightVerificationPlot)
    }

    func testLeftRightLinkedModeAndSetupRefusals() async throws {
        let h = try Harness(audio: .loopback(gainDB: 20, noiseDBFS: -90, roomMode: nil)); defer { h.cleanup() }
        h.audio.speakers = [0: (0, PEQFilter(kind: .peaking, frequency: 150, gainDB: 8, q: 4)),
                            1: (0, PEQFilter(kind: .peaking, frequency: 150, gainDB: 6, q: 4))]
        let (_, w) = await makeWizard(h)
        configureLeftRight(w)
        w.rightSpeakerChannel = 0
        XCTAssertTrue(w.setupProblems.contains(.channelOutOfRange("The left and right speakers must be on different output channels.")))
        w.rightSpeakerChannel = 2
        XCTAssertTrue(w.setupProblems.contains(.channelOutOfRange("The loopback output must differ from the speaker channels.")))
        await w.playLevelCheck()
        XCTAssertEqual(h.audio.callCount, 0, "refused before any audio")
        w.rightSpeakerChannel = 1
        w.positions = 2
        await w.playLevelCheck()
        await w.measureNextPosition()
        XCTAssertEqual(w.completed.count, 1); XCTAssertEqual(w.completedRight.count, 1)
        await w.measureNextPosition()
        w.continueToResult()
        XCTAssertEqual(w.step, .result)
        XCTAssertEqual(w.rightOutcome?.positions.count, 2)
        w.stereoFitMode = .linked
        await w.runFit()
        let st = try XCTUnwrap(w.stereoFit)
        XCTAssertEqual(st.left.filters, st.right.filters)
        w.saveProfile()
        let p = try XCTUnwrap(w.savedProfile)
        XCTAssertEqual(p.eq(for: .left).filters, p.eq(for: .right).filters)
        w.measureAgain()
        XCTAssertNil(w.rightOutcome); XCTAssertTrue(w.completedRight.isEmpty); XCTAssertNil(w.stereoFit)
    }

    // MARK: Mic-cal invert

    func testMicCalInvertIsAppliedAndRememberedPerFile() async throws {
        let h = try Harness(audio: .loopback(gainDB: 20, noiseDBFS: -90, roomMode: nil)); defer { h.cleanup() }
        let (app, w) = await makeWizard(h)
        let url = h.root.appendingPathComponent("123-4567.txt")
        try "*1000Hz\t-39.3\n20\t0\n1000\t0\n5000\t3\n20000\t3\n".write(to: url, atomically: true, encoding: .utf8)
        w.importMicCal(from: url)
        let id = try XCTUnwrap(w.micCalID)
        XCTAssertFalse(w.micCalInverted)
        await w.playLevelCheck()
        await w.measureNextPosition()
        let normal = try XCTUnwrap(w.outcome?.response.magnitude(at: 10_000))
        w.micCalInverted = true
        XCTAssertEqual(app.settings.settings.invertedMicCalibrations, [id])
        XCTAssertEqual(w.effectiveMicCalibration?.inverted, true)
        w.measureAgain()
        await w.playLevelCheck()
        await w.measureNextPosition()
        let inverted = try XCTUnwrap(w.outcome?.response.magnitude(at: 10_000))
        XCTAssertEqual(inverted - normal, 6, accuracy: 0.3, "−3 dB subtracted vs +3 dB added")

        let w2 = app.makeWizard()
        w2.inputUID = Devices.virtualLoop.uid
        XCTAssertEqual(w2.micCalID, id)
        XCTAssertTrue(w2.micCalInverted, "remembered with the calibration")
        w2.micCalID = nil
        XCTAssertFalse(w2.micCalInverted)
        w2.micCalID = id
        w2.micCalInverted = false
        XCTAssertEqual(app.settings.settings.invertedMicCalibrations, [])
    }

    // MARK: Verify bands

    func testVerifyMarksBandsOutsideTheUsableRangeNotAssessed() {
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 24)
        let bumpy = FrequencyResponse(frequencies: grid, magnitudeDB: grid.map { abs(log2($0 / 40)) < 0.4 ? 12 : 0 })
        let v = WizardAnalysis.verify(response: bumpy, target: .flat, band: 20...16_000, predicted: nil, toleranceDB: 3,
                                      quality: .warn, usableRange: 90...20_000)
        XCTAssertTrue(v.pass, "\(v.bands)")
        XCTAssertTrue(v.notAssessedBands.contains { abs($0 - 31.25) < 0.1 })
        XCTAssertTrue(v.bands.contains { !$0.assessed && $0.pass })
        XCTAssertTrue(v.headline.contains("too noisy to assess"), v.headline)
        XCTAssertEqual(v.band.lowerBound, 90)
        let all = WizardAnalysis.verify(response: bumpy, target: .flat, band: 20...16_000, predicted: nil, toleranceDB: 3, quality: .warn)
        XCTAssertFalse(all.pass)
        XCTAssertTrue(all.bands.allSatisfy(\.assessed))
    }

    // MARK: Virtual output guard

    static let mpOutput = DeviceSummary(uid: MonitorPowerVirtualDevice.outputUID, name: "MonitorPower Output", transport: "virtual",
                                        isVirtual: true, outputChannels: 2, sampleRate: 48_000, isDefaultOutput: true)

    func testEngineIsNotStartedIntoMonitorPowerOutput() async throws {
        let h = try Harness(devices: [Self.mpOutput, Devices.virtualLoop]); defer { h.cleanup() }
        let app = await h.makeApp()
        XCTAssertNotNil(app.virtualOutputNotice)
        XCTAssertTrue(app.virtualOutputNotice?.contains("fallback path is not built") == true)
        await app.acknowledgeIntroAndStart()
        XCTAssertEqual(h.engine.startCount, 0, "never tries to correct into the virtual output")
        XCTAssertFalse(app.engineEnabled)
        XCTAssertEqual(app.error?.title, "Pick your real output")
        XCTAssertEqual(app.error?.recovery, .openSoundSettings)
        // Switching to a real output clears the notice and correction starts by itself (T53: no on/off switch).
        let real = DeviceSummary(uid: "real", name: "Real Out", transport: "usb", outputChannels: 2, sampleRate: 48_000,
                                 isDefaultOutput: true)
        h.engine.simulateOutputChange(real.outputIdentity)   // the fake engine follows the default output like the live one
        h.devices.set([real])
        await waitUntil { app.engineEnabled }
        await waitUntil { app.virtualOutputNotice == nil }
        XCTAssertEqual(h.engine.startCount, 1)
        XCTAssertNil(app.error)
    }

    func testEngineFailureForTheVirtualOutputMapsToTheSameMessage() {
        let e = ErrorMapper.map(EngineFailure.unsupportedOutput(name: "MonitorPower Output",
                                                                reason: CorrectionEngine.virtualOutputRefusalReason))
        XCTAssertEqual(e.title, "Pick your real output")
        XCTAssertTrue(e.message.contains("fallback path"))
        XCTAssertEqual(ErrorMapper.map(EngineFailure.unsupportedOutput(name: "Agg", reason: "aggregate")).title, "Can't correct Agg")
        XCTAssertTrue(AppModel.isUncorrectableVirtualOutput(uid: MonitorPowerVirtualDevice.outputUID))
        XCTAssertFalse(AppModel.isUncorrectableVirtualOutput(uid: MonitorPowerVirtualDevice.micUID))
    }

    // MARK: AutoEq refit

    func testHeadphoneLibraryRefitToMyTarget() async throws {
        let phones = DeviceSummary(uid: "BuiltIn", name: "MacBook Speakers", transport: "builtIn", outputChannels: 2,
                                   outputDataSource: "Headphones", isDefaultOutput: true)
        let h = try Harness(devices: [phones]); defer { h.cleanup() }
        let app = await h.makeApp()
        try HeadphoneLibraryTests().route(h, app)
        let lib = app.makeHeadphoneLibrary()
        await lib.loadIndex()
        lib.query = "acme"
        await lib.search()
        await lib.select(try XCTUnwrap(lib.results.first).model)
        XCTAssertNotNil(lib.preview)
        XCTAssertTrue(lib.refitTargets.contains { $0.id == "headphone.harman-oe-2018" })
        XCTAssertTrue(lib.refitTargets.allSatisfy { $0.category == .headphoneOverEar || $0.category == .headphoneInEar })
        lib.refitTargetID = TargetCurve.flat.id
        let fit = try XCTUnwrap(lib.refitResult)
        XCTAssertFalse(fit.filters.isEmpty)
        let p = try XCTUnwrap(lib.importSelected())
        XCTAssertEqual(p.filters, fit.filters)
        XCTAssertEqual(p.preampDB, fit.preampDB)
        XCTAssertEqual(p.targetID, TargetCurve.flat.id)
        XCTAssertEqual(p.attribution?.source, "oratory1990", "attribution kept")
        XCTAssertTrue(p.notes.contains("Refitted by MonitorPower"))
        lib.refitTargetID = nil
        XCTAssertNil(lib.refitResult)
        XCTAssertEqual(lib.previewPlot?.traces.map(\.role), [.measurement, .target, .predicted])
    }
}

@MainActor
final class T23ProfileEditorTests: XCTestCase {
    /// Editing a left/right profile in More → Profiles keeps the right channel's EQ (it used to be dropped).
    func testEditorKeepsTheRightChannel() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        var p = Profile(name: "LR")
        let right = EQSettings(preampDB: -2, filters: [PEQFilter(kind: .peaking, frequency: 3000, gainDB: -4, q: 2)])
        p.stereoEQ = StereoEQ(left: EQSettings(preampDB: -4, filters: [PEQFilter(kind: .peaking, frequency: 150, gainDB: -6, q: 3)]),
                              right: right)
        let saved = try app.save(p)
        let m = app.makeProfileManager()
        m.selectedProfileID = saved.id
        m.setPreamp(-5)
        m.saveDraft()
        let back = try app.store.load(id: saved.id)
        XCTAssertEqual(back.eq(for: .left).preampDB, -5)
        XCTAssertEqual(back.eq(for: .right), right)
        XCTAssertFalse(back.isStereoLinked)
    }
}

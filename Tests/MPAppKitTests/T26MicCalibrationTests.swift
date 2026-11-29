import Foundation
import MPCore
import MPCurves
import MPProfile
import XCTest
@testable import MPAppKit

/// T26 app UI: the "Calibrate a microphone" flow on the simulated measurement chain (`FakeAudioRunner` with
/// per-input-channel capsules). Nothing here touches audio hardware.
@MainActor
final class T26MicCalibrationTests: XCTestCase {
    /// The mic being calibrated: a bass shelf and a presence peak.
    let dutFilters = [PEQFilter(kind: .lowShelf, frequency: 200, gainDB: -3, q: 0.7),
                      PEQFilter(kind: .peaking, frequency: 6_000, gainDB: 4, q: 1)]
    /// The calibrated reference mic.
    let refFilters = [PEQFilter(kind: .peaking, frequency: 2_000, gainDB: -2, q: 1),
                      PEQFilter(kind: .peaking, frequency: 10_000, gainDB: 3, q: 1.5)]

    static let checkFrequencies: [Double] = [150, 400, 3_000, 6_000, 9_000]

    func response(_ filters: [PEQFilter], _ f: Double) -> Double {
        FilterCascade.response(filters: filters, frequencies: [f], sampleRate: 48_000).magnitudeDB[0]
    }

    /// The filters' response as a cal file (the reference mic's vendor file: its own response).
    func writeCal(_ filters: [PEQFilter], to url: URL) throws {
        let grid = FrequencyGrid.logSpaced(fmin: 10, fmax: 24_000, pointsPerOctave: 24)
        let r = FilterCascade.response(filters: filters, frequencies: grid, sampleRate: 48_000)
        let text = zip(r.frequencies, r.magnitudeDB).map { String(format: "%.3f\t%.4f", $0, $1) }.joined(separator: "\n")
        try ("*1000Hz\t-40.0\n" + text + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    /// A calibrator on the virtual loop device (no physical-output confirmation needed), 3 s sweeps.
    func makeModel(_ h: Harness, method: MicTransferMethod) async -> (AppModel, MicTransferCalibrationModel) {
        let app = await h.makeApp()
        let m = app.makeMicCalibrator()
        m.method = method
        m.outputUID = Devices.virtualLoop.uid
        m.outputChannels = [0]
        m.inputUID = Devices.virtualLoop.uid
        m.dutChannel = 0
        m.referenceChannel = 1
        m.sweepDuration = 3
        m.takes = 2
        return (app, m)
    }

    /// Raises the ceiling and level to −16 dBFS (the fake chain then reads about −26 dBFS: "good").
    func loud(_ m: MicTransferCalibrationModel) {
        for _ in 0..<4 { m.raiseCeiling() }
        while m.canRaiseLevel { m.raiseLevel() }
    }

    /// The derived curve matches `expected` (normalised at 1 kHz) inside the trustworthy range.
    func assertMatches(_ r: MicTransferResult?, _ expected: [PEQFilter], tolerance: Double = 0.5,
                       file: StaticString = #filePath, line: UInt = #line) {
        guard let r else { return XCTFail("no result", file: file, line: line) }
        let e0 = response(expected, 1000)
        for f in Self.checkFrequencies where r.trustedRange.contains(f) {
            XCTAssertEqual(r.calibration.deviation(at: f), response(expected, f) - e0, accuracy: tolerance, "at \(f) Hz", file: file, line: line)
        }
        XCTAssertLessThanOrEqual(r.trustedRange.lowerBound, 150, file: file, line: line)
        XCTAssertGreaterThanOrEqual(r.trustedRange.upperBound, 9_000, file: file, line: line)
    }

    // MARK: Methods end to end

    func testSideBySideEndToEnd() async throws {
        let h = try Harness(); defer { h.cleanup() }
        h.audio.inputCapsules = [0: dutFilters, 1: refFilters]
        let (_, m) = await makeModel(h, method: .sideBySide)
        let cal = h.root.appendingPathComponent("Reference EMM.txt")
        try writeCal(refFilters, to: cal)
        m.importReferenceCal(from: cal)
        XCTAssertEqual(m.referenceCalID, "Reference EMM.txt")
        XCTAssertTrue(m.setupWarnings.isEmpty)
        m.goTo(.setup); m.goTo(.level)
        XCTAssertEqual(m.step, .level)
        loud(m)
        await m.playLevelCheck()
        XCTAssertEqual(m.readings.map(\.channel), [0, 1])
        XCTAssertEqual(m.readings.map(\.label), ["New mic", "Reference mic"])
        XCTAssertNil(m.levelRefusal)
        await m.measureNext()
        XCTAssertNil(m.error?.message)
        XCTAssertEqual(h.audio.callCount, 1 + 2, "level check + one sweep per take, both mics recorded at once")
        XCTAssertTrue(h.audio.requests.allSatisfy { $0.inputChannels == [0, 1] && !$0.allowPhysicalOutput })
        XCTAssertTrue(h.audio.requests.allSatisfy { $0.maxOutputGainDB == -16 })
        XCTAssertEqual(m.step, .result)
        XCTAssertEqual(m.dutTakes.count, 2)
        XCTAssertEqual(m.referenceTakes.count, 2)
        assertMatches(m.result, dutFilters)
        XCTAssertEqual(m.result?.method, .sideBySide)
        XCTAssertNotNil(m.result?.repeatSpreadDB, "two takes enable the repeatability check")
        XCTAssertNotNil(m.resultPlot)
        XCTAssertEqual(m.resultPlot?.shadeUntrusted, true)
        XCTAssertEqual(m.resultPlot?.usableRange?.upperBound, min(m.result?.trustedRange.upperBound ?? 0, 20_000), "the plot's span is 20 Hz–20 kHz")
        XCTAssertTrue(m.resultFacts.contains { $0.label == "Reference calibration" })

        // The invert option changes the reference correction and re-derives from the same sweeps.
        m.referenceCalInverted = true
        XCTAssertEqual(h.audio.callCount, 3, "re-deriving plays nothing")
        let inverted = try XCTUnwrap(m.result)
        XCTAssertEqual(inverted.calibration.deviation(at: 9_000),
                       response(dutFilters, 9_000) - response(dutFilters, 1000) - 2 * (response(refFilters, 9_000) - response(refFilters, 1000)),
                       accuracy: 0.6)
        XCTAssertTrue(h.audio.inputCapsules.count == 2)
    }

    func testSubstitutionTwoStageStateMachine() async throws {
        let h = try Harness(); defer { h.cleanup() }
        h.audio.inputCapsules = [0: refFilters]
        let (app, m) = await makeModel(h, method: .substitution)
        let cal = h.root.appendingPathComponent("ref.txt")
        try writeCal(refFilters, to: cal)
        m.importReferenceCal(from: cal)
        XCTAssertEqual(m.recordedChannels, [0])
        XCTAssertEqual(m.substitutionStage, .reference)
        XCTAssertEqual(m.nextMeasurementTitle, "Measure the reference mic")

        // Swapping before the reference was measured is refused.
        m.confirmSwap()
        XCTAssertEqual(m.substitutionStage, .reference)
        XCTAssertEqual(m.error?.message, MicCalibrationRefusal.referenceNotMeasured.message)

        m.goTo(.level)
        loud(m)
        await m.playLevelCheck()
        XCTAssertEqual(m.readings.first?.label, "Reference mic")
        await m.measureNext()
        XCTAssertNil(m.error?.message)
        XCTAssertEqual(m.substitutionStage, .swap)
        XCTAssertEqual(m.step, .measure)
        XCTAssertEqual(m.referenceTakes.count, 2)
        XCTAssertTrue(m.dutTakes.isEmpty)
        XCTAssertNil(m.result, "nothing derived after the first stage")
        XCTAssertTrue(m.readings.isEmpty, "the reference reading doesn't count for the new mic")

        // Level locked from now on.
        XCTAssertTrue(m.levelLocked)
        m.raiseLevel(); m.lowerLevel(); m.raiseCeiling()
        XCTAssertEqual(m.levelDBFS, -16)
        XCTAssertEqual(m.ceilingDBFS, -16)

        // Before the swap is confirmed nothing plays.
        let calls = h.audio.callCount
        await m.measureNext()
        XCTAssertEqual(m.error?.message, MicCalibrationRefusal.swapNotConfirmed.message)
        await m.playLevelCheck()
        XCTAssertEqual(h.audio.callCount, calls)
        XCTAssertEqual(m.substitutionStage, .swap)

        // The user swaps the mics.
        h.audio.inputCapsules = [0: dutFilters]
        m.confirmSwap()
        XCTAssertEqual(m.substitutionStage, .dut)
        XCTAssertEqual(m.step, .level)
        XCTAssertEqual(m.levelRefusal, .wizard(.levelNotChecked))
        XCTAssertEqual(m.nextMeasurementTitle, "Measure the new mic")
        await m.measureNext()
        XCTAssertEqual(h.audio.callCount, calls, "the new mic needs its own level check")
        await m.playLevelCheck()
        XCTAssertEqual(m.readings.first?.label, "New mic")
        await m.measureNext()
        XCTAssertNil(m.error?.message)
        XCTAssertEqual(m.substitutionStage, .done)
        XCTAssertEqual(m.step, .result)
        XCTAssertEqual(h.audio.callCount, calls + 1 + 2)
        XCTAssertEqual(Set(h.audio.requests.map(\.maxOutputGainDB)), [-16], "both mics heard the same level")
        assertMatches(m.result, dutFilters)
        XCTAssertEqual(m.result?.method, .substitution)
        XCTAssertTrue(m.result?.notes.first?.contains("Substitution") == true)
        XCTAssertEqual(app.settings.settings.lastMeasurementInputUID, Devices.virtualLoop.uid)

        // Measure again goes back to the reference stage.
        m.measureAgain()
        XCTAssertEqual(m.substitutionStage, .reference)
        XCTAssertTrue(m.referenceTakes.isEmpty)
        XCTAssertNil(m.result)
        XCTAssertFalse(m.levelLocked)
        XCTAssertEqual(m.step, .level)
    }

    func testLoopbackEndToEnd() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let chain = [PEQFilter(kind: .highPass, frequency: 25, gainDB: 0, q: 0.7), PEQFilter(kind: .highShelf, frequency: 8_000, gainDB: -2, q: 0.7)]
        h.audio.inputCapsules = [0: chain]
        let (_, m) = await makeModel(h, method: .loopback)
        XCTAssertNil(m.effectiveReferenceCalibration, "no reference calibration for loopback")
        m.goTo(.level)
        loud(m)
        await m.playLevelCheck()
        XCTAssertEqual(m.readings.map(\.label), ["Line input"])
        await m.measureNext()
        XCTAssertNil(m.error?.message)
        XCTAssertTrue(h.audio.requests.allSatisfy { $0.inputChannels == [0] })
        assertMatches(m.result, chain)
        let r = try XCTUnwrap(m.result)
        XCTAssertEqual(r.offsetDB, -10 + response(chain, 1000), accuracy: 0.3, "the fake chain's −10 dB gain")
        XCTAssertFalse(r.warnings.contains { $0.code == .levelMismatch }, "no level check for loopback")
        XCTAssertTrue(r.notes.first?.contains("Loopback") == true)
    }

    func testKnownResponseFromAProfileMeasurement() async throws {
        let h = try Harness(audio: .loopback(gainDB: -10, noiseDBFS: -90, roomMode: PEQFilter(kind: .peaking, frequency: 300, gainDB: 6, q: 2)))
        defer { h.cleanup() }
        h.audio.inputCapsules = [0: dutFilters]
        let (app, m) = await makeModel(h, method: .knownResponse)
        XCTAssertEqual(m.setupProblems, [.noKnownResponse])
        m.goTo(.level)
        XCTAssertEqual(m.step, .method, "refused without a known response")
        await m.playLevelCheck()
        XCTAssertEqual(h.audio.callCount, 0)

        // The speaker as measured earlier with a calibrated mic: room mode and the chain's −10 dB.
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 48)
        let speaker = FilterCascade.response(filters: [PEQFilter(kind: .peaking, frequency: 300, gainDB: 6, q: 2)], preampDB: -10,
                                             frequencies: grid, sampleRate: 48_000)
        let snap = MeasurementSnapshot(label: "Listening position", raw: FrequencyResponse(frequencies: grid, magnitudeDB: speaker.magnitudeDB))
        let saved = try app.save(Profile(name: "Monitors (measured)", measurements: [snap], source: .measured))
        let source = try XCTUnwrap(m.knownSources.first { $0.id.contains(saved.id.uuidString) })
        XCTAssertEqual(source.label, "Monitors (measured) — Listening position")
        m.knownSourceID = source.id
        XCTAssertTrue(m.setupProblems.isEmpty)
        m.goTo(.level)
        XCTAssertEqual(m.step, .level)
        loud(m)
        await m.playLevelCheck()
        await m.measureNext()
        XCTAssertNil(m.error?.message)
        assertMatches(m.result, dutFilters, tolerance: 0.6)
        XCTAssertEqual(m.result?.method, .knownResponse)
        XCTAssertTrue(m.resultFacts.contains { $0.label == "Known response" })
    }

    func testKnownResponseImportFromTextAndMeasurementJSON() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (_, m) = await makeModel(h, method: .knownResponse)
        let txt = h.root.appendingPathComponent("speaker.txt")
        try "* REW export\n20 -3.0\n100 0.0\n1000 0.5\n10000 -1.0\n20000 -6.0\n".write(to: txt, atomically: true, encoding: .utf8)
        m.importKnownResponse(from: txt)
        XCTAssertNil(m.error?.message)
        XCTAssertEqual(m.knownSource?.label, "speaker.txt")
        XCTAssertEqual(m.knownSource?.response.count, 5)
        XCTAssertNil(m.knownSource?.usableRange)

        let json = h.root.appendingPathComponent("speaker.json")
        try """
        {"format": "monitorpower.measurement", "response": {"frequencies": [20, 100, 1000, 10000, 20000], "magnitudeDB": [-3, 0, 0.5, -1, -6]},
         "quality": {"verdict": "pass", "usableRange": {"low": 35, "high": 18000},
                     "bandSNR": [{"centerFrequency": 63, "snrDB": 30, "effectiveSNRDB": 41}, {"centerFrequency": 1000, "snrDB": 50, "effectiveSNRDB": 62}]}}
        """.write(to: json, atomically: true, encoding: .utf8)
        m.importKnownResponse(from: json)
        XCTAssertNil(m.error?.message)
        XCTAssertEqual(m.knownSource?.label, "speaker.json")
        XCTAssertEqual(m.knownSource?.usableRange, 35...18_000)
        XCTAssertEqual(m.knownSource?.effectiveSNR?.magnitudeDB, [41, 62])
        XCTAssertEqual(m.importedKnownSources.count, 2)

        let bad = h.root.appendingPathComponent("bad.txt")
        try "nothing here\n".write(to: bad, atomically: true, encoding: .utf8)
        m.importKnownResponse(from: bad)
        XCTAssertNotNil(m.error)
        XCTAssertEqual(m.knownSource?.label, "speaker.json", "a bad file doesn't replace the selection")
    }

    // MARK: Refusals

    func testPhysicalOutputNeedsConfirmationAndNothingPlays() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let m = app.makeMicCalibrator()
        m.method = .loopback
        m.outputUID = Devices.speakers.uid
        m.inputUID = Devices.speakers.uid
        XCTAssertTrue(m.outputIsPhysical)
        XCTAssertFalse(m.physicalOutputConfirmed)
        XCTAssertEqual(m.setupProblems, [.wizard(.physicalOutputNotConfirmed(deviceName: Devices.speakers.name))])
        m.goTo(.level)
        XCTAssertEqual(m.step, .method)
        await m.playLevelCheck()
        await m.measureNext()
        XCTAssertEqual(h.audio.callCount, 0)
        XCTAssertTrue(m.error?.message.contains("real output") == true)

        m.physicalOutputConfirmed = true
        await m.playLevelCheck()
        XCTAssertEqual(h.audio.callCount, 1)
        XCTAssertEqual(h.audio.requests[0].allowPhysicalOutput, true)
        XCTAssertEqual(h.audio.requests[0].maxOutputGainDB, -40, "starts at the default ceiling")
        m.outputUID = Devices.builtInSpeakers.uid
        XCTAssertFalse(m.physicalOutputConfirmed, "changing the output clears the confirmation")
    }

    func testSetupRefusals() async throws {
        var h = try Harness(); defer { h.cleanup() }
        let (_, m) = await makeModel(h, method: .sideBySide)
        m.referenceChannel = 0
        XCTAssertEqual(m.setupProblems, [.sameInputChannel])
        m.referenceChannel = 9
        XCTAssertTrue(m.setupProblems.contains { if case .wizard(.channelOutOfRange) = $0 { return true }; return false })
        m.referenceChannel = 1
        XCTAssertTrue(m.setupProblems.isEmpty)
        XCTAssertEqual(m.setupWarnings.count, 1, "no reference cal: warned, not refused")
        m.outputChannels = []
        XCTAssertEqual(m.setupProblems, [.wizard(.noOutputChannels)])
        await m.playLevelCheck()
        XCTAssertEqual(h.audio.callCount, 0)

        // Microphone denied and safe mode refuse before any audio.
        h.permissions = FakePermissions(mic: .denied, grantOnRequest: false)
        let (_, denied) = await makeModel(h, method: .loopback)
        await denied.playLevelCheck()
        XCTAssertEqual(denied.error?.recovery, .openMicrophoneSettings)
        let safe = try Harness(safeMode: true); defer { safe.cleanup() }
        let (_, s) = await makeModel(safe, method: .loopback)
        await s.playLevelCheck()
        XCTAssertTrue(s.error?.message.contains("Safe mode") == true)
        XCTAssertEqual(h.audio.callCount + safe.audio.callCount, 0)
    }

    func testClippingAndUncheckedLevelBlockTheSweep() async throws {
        let h = try Harness(audio: .clipping); defer { h.cleanup() }
        let (_, m) = await makeModel(h, method: .loopback)
        await m.measureNext()
        XCTAssertEqual(h.audio.callCount, 0, "no sweep before a level check")
        XCTAssertEqual(m.error?.message, WizardRefusal.levelNotChecked.message)
        await m.playLevelCheck()
        XCTAssertEqual(m.readings.first?.reading.verdict, .clipping)
        XCTAssertEqual(m.levelRefusal, .wizard(.inputClipping))
        await m.measureNext()
        XCTAssertEqual(h.audio.callCount, 1)
        // A changed level makes the reading stale.
        m.lowerLevel()
        XCTAssertEqual(m.levelRefusal, .wizard(.levelNotChecked))
    }

    func testUnusableMeasurementIsRefusedAndNothingDerived() async throws {
        let h = try Harness(audio: .noiseOnly(dBFS: -50)); defer { h.cleanup() }
        let (_, m) = await makeModel(h, method: .loopback)
        m.takes = 1
        await m.playLevelCheck()
        XCTAssertNil(m.levelRefusal, "noise reads as a (low) signal")
        await m.measureNext()
        XCTAssertNotNil(m.error)
        XCTAssertEqual(m.error?.recovery, .measureAgain)
        XCTAssertNil(m.result)
        XCTAssertTrue(m.dutTakes.isEmpty)
        m.saveToLibrary()
        XCTAssertEqual(m.error?.message, MicCalibrationRefusal.nothingToSave.message)
        XCTAssertTrue(m.app.micCals.entries.isEmpty)
    }

    func testCoreRefusalIsShownAndBlocksSaving() async throws {
        let h = try Harness(); defer { h.cleanup() }
        h.audio.inputCapsules = [0: dutFilters]
        let (_, m) = await makeModel(h, method: .knownResponse)
        // A known response that doesn't reach 1 kHz: the core can't normalise.
        let txt = h.root.appendingPathComponent("tweeter.txt")
        try "2000 0\n5000 1\n10000 0\n20000 -3\n".write(to: txt, atomically: true, encoding: .utf8)
        m.importKnownResponse(from: txt)
        m.goTo(.level)
        loud(m)
        await m.playLevelCheck()
        await m.measureNext()
        XCTAssertEqual(m.step, .result)
        XCTAssertNil(m.result)
        XCTAssertTrue(m.resultProblem?.contains("normalisation") == true, m.resultProblem ?? "")
        XCTAssertEqual(m.resultHeadline, m.resultProblem)
        m.goTo(.save)
        XCTAssertEqual(m.step, .result)
        XCTAssertEqual(m.error?.message, MicCalibrationRefusal.nothingToSave.message)

        // Choosing a usable known response re-derives from the same sweep, without playing again.
        let calls = h.audio.callCount
        let full = h.root.appendingPathComponent("full.txt")
        try "20 0\n1000 0\n20000 0\n".write(to: full, atomically: true, encoding: .utf8)
        m.importKnownResponse(from: full)
        XCTAssertNotNil(m.result)
        XCTAssertNil(m.resultProblem)
        XCTAssertEqual(h.audio.callCount, calls)
    }

    func testChangingTheSetupDiscardsMeasurements() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (_, m) = await makeModel(h, method: .loopback)
        loud(m)
        await m.playLevelCheck()
        await m.measureNext()
        XCTAssertNotNil(m.result)
        m.takes = 1
        XCTAssertNil(m.result)
        XCTAssertTrue(m.dutTakes.isEmpty)
        XCTAssertTrue(m.readings.isEmpty)
    }

    // MARK: Saving

    func testSavedFilesRoundTripThroughTheParserAndUseNow() async throws {
        let h = try Harness(); defer { h.cleanup() }
        h.audio.inputCapsules = [0: dutFilters]
        let (app, m) = await makeModel(h, method: .loopback)
        let openWizard = app.makeWizard()
        openWizard.inputUID = Devices.virtualLoop.uid
        loud(m)
        await m.playLevelCheck()
        await m.measureNext()
        let result = try XCTUnwrap(m.result)
        XCTAssertFalse(m.calibrationName.isEmpty, "a default name is offered")

        // Refusals: use-now before saving, empty name.
        m.useForInputNow()
        XCTAssertEqual(m.error?.message, MicCalibrationRefusal.notSavedYet.message)
        m.calibrationName = "  "
        m.saveToLibrary()
        XCTAssertEqual(m.error?.message, MicCalibrationRefusal.noName.message)
        XCTAssertNil(m.savedEntry)

        // REW / Dayton layout.
        m.goTo(.save)
        XCTAssertEqual(m.step, .save)
        m.calibrationName = "Lav: ch 1"
        m.serialNumber = "SN-42"
        m.fileStyle = .rew
        XCTAssertEqual(m.fileName, "Lav- ch 1.txt")
        let revision = app.micCalRevision
        m.saveToLibrary()
        XCTAssertNil(m.error?.message)
        let rew = try XCTUnwrap(m.savedEntry)
        XCTAssertEqual(rew.id, "Lav- ch 1.txt")
        XCTAssertGreaterThan(app.micCalRevision, revision)
        XCTAssertNotNil(app.micCals.entry(id: rew.id))
        let parsed = try MicCalibration.load(contentsOf: rew.url)
        XCTAssertEqual(parsed.format, .dayton)
        XCTAssertEqual(parsed.serialNumber, "SN-42")
        XCTAssertEqual(parsed.sensitivityDB ?? .nan, result.offsetDB, accuracy: 0.001)
        XCTAssertEqual(parsed.sensitivityFrequencyHz, 1000)
        XCTAssertFalse(parsed.inverted)
        XCTAssertEqual(parsed.response.count, result.calibration.response.count)
        for (a, b) in zip(parsed.response.magnitudeDB, result.calibration.response.magnitudeDB) { XCTAssertEqual(a, b, accuracy: 0.0006) }
        for (a, b) in zip(parsed.response.frequencies, result.calibration.response.frequencies) { XCTAssertEqual(a, b, accuracy: 0.0006) }
        let text = try String(contentsOf: rew.url, encoding: .utf8)
        XCTAssertTrue(text.contains("MonitorPower mic transfer calibration (electrical loopback)"))
        XCTAssertTrue(text.contains("Trustworthy from"))

        // miniDSP layout.
        m.fileStyle = .miniDSP
        m.calibrationName = "Lav UMIK style"
        m.saveToLibrary()
        let umik = try XCTUnwrap(m.savedEntry)
        XCTAssertNotEqual(umik.id, rew.id)
        let p2 = try MicCalibration.load(contentsOf: umik.url)
        XCTAssertEqual(p2.format, .miniDSP)
        XCTAssertEqual(p2.serialNumber, "SN-42")
        XCTAssertEqual(p2.sensitivityDB ?? .nan, result.offsetDB, accuracy: 0.0001)
        for (a, b) in zip(p2.response.magnitudeDB, result.calibration.response.magnitudeDB) { XCTAssertEqual(a, b, accuracy: 0.0006) }

        // A copy at a chosen location.
        let copy = h.root.appendingPathComponent("exported cal.txt")
        m.exportCopy(to: copy)
        XCTAssertEqual(m.exportedURL, copy)
        XCTAssertEqual(try MicCalibration.load(contentsOf: copy).response.count, result.calibration.response.count)

        // Use now: the input's calibration, picked up by an open wizard and by a new one.
        XCTAssertEqual(m.useNowTitle, "Use this calibration for \(Devices.virtualLoop.name) now")
        app.settings.update { $0.invertedMicCalibrations = [umik.id] }   // a stale flag must not survive
        m.useForInputNow()
        XCTAssertTrue(m.assignedToInput)
        XCTAssertEqual(app.settings.settings.micCalibrationByInputUID[Devices.virtualLoop.uid], umik.id)
        XCTAssertFalse(app.settings.settings.invertedMicCalibrations.contains(umik.id))
        openWizard.reloadMicCalAssignment()
        XCTAssertEqual(openWizard.micCalID, umik.id)
        XCTAssertFalse(openWizard.micCalInverted)
        let fresh = app.makeWizard()
        fresh.inputUID = Devices.virtualLoop.uid
        XCTAssertEqual(fresh.micCalID, umik.id)
    }

    func testMethodTextsAndPlotShading() {
        for m in MicTransferCalibrationModel.methods {
            XCTAssertFalse(MicTransferCalibrationModel.explanation(m).isEmpty)
            XCTAssertFalse(MicTransferCalibrationModel.explanation(m).contains("\n"))
        }
        XCTAssertEqual(Set(MicTransferCalibrationModel.methods), Set(MicTransferMethod.allCases))
        let r = FrequencyResponse(frequencies: [20, 1000, 20_000], magnitudeDB: [-2, 0, 1])
        let p = PlotModel.micCalibration(calibration: r, unheld: r, trustedRange: 50...15_000)
        XCTAssertTrue(p.shadeUntrusted)
        XCTAssertEqual(p.traces.count, 2)
        XCTAssertLessThanOrEqual(p.dbRange.lowerBound, -10)
        XCTAssertGreaterThanOrEqual(p.dbRange.upperBound, 10)
    }
}

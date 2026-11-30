import Foundation
import MPCore
import MPCurves
import MPMeasure
import MPProfile
import XCTest
@testable import MPAppKit

/// T34: guided multi-position measurement — sequencing, running average, redo, drop, centre-only mode,
/// consistency notes, left/right, per-position data in the saved snapshot.
@MainActor
final class T34GuidedMeasureTests: XCTestCase {
    private let clean = FakeAudioRunner.Behaviour.loopback(gainDB: 20, noiseDBFS: -90, roomMode: nil)
    private func withMode(_ f: PEQFilter) -> FakeAudioRunner.Behaviour { .loopback(gainDB: 20, noiseDBFS: -90, roomMode: f) }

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

    private func level(at f: Double, _ r: FrequencyResponse?) -> Double {
        guard let r, let i = r.frequencies.indices.min(by: { abs(r.frequencies[$0] - f) < abs(r.frequencies[$1] - f) }) else { return .nan }
        return r.magnitudeDB[i]
    }

    func testSequencingRunningAverageAndContinue() async throws {
        let h = try Harness(audio: clean); defer { h.cleanup() }
        let (_, w) = await makeWizard(h)
        w.positions = 3
        XCTAssertEqual(w.spots.map(\.name), ["centre", "left", "right"])
        XCTAssertEqual(w.nextSpot, 1)
        XCTAssertFalse(w.isCentreOnly)
        await w.playLevelCheck()
        XCTAssertEqual(w.spotState(1), .next)
        XCTAssertEqual(w.spotState(2), .pending)
        XCTAssertTrue(w.spotInstruction(1).contains("centre"))
        XCTAssertTrue(w.spotInstruction(2).contains("40 cm to the left"), w.spotInstruction(2))

        await w.measureNextPosition()
        XCTAssertNil(w.error, "\(String(describing: w.error))")
        XCTAssertEqual(w.step, .measure)
        XCTAssertEqual(w.takes.map(\.spot), [1])
        XCTAssertEqual(w.outcome?.positions.count, 1, "running average after the first position")
        XCTAssertEqual(w.spotState(1), .measured)
        XCTAssertEqual(w.spotState(2), .next)
        XCTAssertEqual(w.positionOverlayPlot()?.traces.map(\.label), ["Position 1", "Target"])
        XCTAssertTrue(w.canContinueToResult, "may continue early with the positions measured so far")

        await w.measureNextPosition()
        XCTAssertEqual(w.outcome?.positions.count, 2)
        XCTAssertEqual(w.positionOverlayPlot()?.traces.map(\.label), ["Position 1", "Position 2", "Average", "Target"])
        await w.measureNextPosition()
        XCTAssertTrue(w.allPositionsDone)
        XCTAssertNil(w.nextSpot)
        XCTAssertEqual(w.step, .measure, "several positions: stays for redo/drop")
        XCTAssertEqual(w.outcome?.positions.count, 3)
        await w.measureNextPosition()
        XCTAssertEqual(w.takes.count, 3, "nothing more to measure")
        XCTAssertEqual(h.audio.callCount, 4, "level check + 3 sweeps")

        w.continueToResult()
        XCTAssertEqual(w.step, .result)
        w.back()
        XCTAssertEqual(w.step, .measure, "back to Measure keeps the positions")
        XCTAssertEqual(w.takes.count, 3)
        w.measureAgain()
        XCTAssertTrue(w.takes.isEmpty); XCTAssertNil(w.outcome); XCTAssertTrue(w.droppedSpots.isEmpty)
    }

    func testCentreOnlyQuickModeGoesStraightToTheResult() async throws {
        let h = try Harness(audio: clean); defer { h.cleanup() }
        let (_, w) = await makeWizard(h)
        XCTAssertEqual(w.positions, 1)
        XCTAssertTrue(w.isCentreOnly)
        XCTAssertEqual(w.spots.count, 1)
        await w.playLevelCheck()
        await w.measureNextPosition()
        XCTAssertEqual(w.step, .result)
        XCTAssertEqual(w.takes.map(\.spot), [1])
        XCTAssertTrue(w.consistency(spot: 1).isEmpty, "nothing to compare against")
        await w.runFit()
        w.saveProfile()
        XCTAssertNil(try XCTUnwrap(w.savedProfile).measurements[0].positions, "one position: the average is the position")
    }

    func testRedoReplacesThePositionAndTheAverageUpdates() async throws {
        let h = try Harness(audio: clean); defer { h.cleanup() }
        let (_, w) = await makeWizard(h)
        w.positions = 3
        await w.playLevelCheck()
        await w.measureNextPosition()
        h.audio.behaviour = withMode(PEQFilter(kind: .peaking, frequency: 400, gainDB: 12, q: 2))
        await w.measureNextPosition()   // spot 2 with a bump
        h.audio.behaviour = clean
        await w.measureNextPosition()
        let bumped = level(at: 400, w.outcome?.response) - level(at: 2000, w.outcome?.response)
        XCTAssertGreaterThan(bumped, 3, "the bump shows in the average")
        await w.runFit()
        XCTAssertNotNil(w.fit)

        let calls = h.audio.callCount
        await w.redoPosition(2)
        XCTAssertEqual(h.audio.callCount, calls + 1)
        XCTAssertEqual(w.takes.map(\.spot), [1, 2, 3], "replaced, not appended")
        XCTAssertEqual(w.outcome?.positions.count, 3)
        let after = level(at: 400, w.outcome?.response) - level(at: 2000, w.outcome?.response)
        XCTAssertLessThan(abs(after), 1, "average recomputed without the bump")
        XCTAssertNil(w.fit, "a changed average invalidates the fit")
        XCTAssertEqual(w.step, .measure)
    }

    func testDropSkipsThePositionAndCanBeMeasuredAgain() async throws {
        let h = try Harness(audio: clean); defer { h.cleanup() }
        let (_, w) = await makeWizard(h)
        w.positions = 5
        await w.playLevelCheck()
        await w.measureNextPosition()
        await w.measureNextPosition()
        w.dropPosition(2)
        XCTAssertEqual(w.takes.map(\.spot), [1])
        XCTAssertEqual(w.droppedSpots, [2])
        XCTAssertEqual(w.spotState(2), .dropped)
        XCTAssertEqual(w.outcome?.positions.count, 1, "average recomputed")
        XCTAssertEqual(w.nextSpot, 3, "a dropped spot is skipped")
        w.dropPosition(5)   // not measured yet: just skipped
        await w.measureNextPosition()
        await w.measureNextPosition()
        XCTAssertEqual(w.takes.map(\.spot), [1, 3, 4])
        XCTAssertTrue(w.allPositionsDone)
        XCTAssertEqual(w.outcome?.positions.count, 3)

        await w.redoPosition(2)
        XCTAssertEqual(w.takes.map(\.spot), [1, 2, 3, 4])
        XCTAssertEqual(w.droppedSpots, [5])
        XCTAssertEqual(w.outcome?.positions.count, 4)

        // Dropping everything leaves nothing to continue with.
        for s in [1, 2, 3, 4] { w.dropPosition(s) }
        XCTAssertNil(w.outcome)
        XCTAssertFalse(w.canContinueToResult)
        w.continueToResult()
        XCTAssertEqual(w.step, .measure)
    }

    func testLoweringThePositionCountDropsLaterTakes() async throws {
        let h = try Harness(audio: clean); defer { h.cleanup() }
        let (_, w) = await makeWizard(h)
        w.positions = 5
        await w.playLevelCheck()
        for _ in 0..<4 { await w.measureNextPosition() }
        w.dropPosition(5)
        w.positions = 3
        XCTAssertEqual(w.takes.map(\.spot), [1, 2, 3])
        XCTAssertTrue(w.droppedSpots.isEmpty)
        XCTAssertEqual(w.outcome?.positions.count, 3)
        w.positions = 42
        XCTAssertEqual(w.positions, 9, "clamped")
        XCTAssertEqual(w.nextSpot, 4)
        w.positions = 0
        XCTAssertEqual(w.positions, 1)
    }

    func testConsistencyFlagsTrebleAndCallsBassNormal() async throws {
        let h = try Harness(audio: clean); defer { h.cleanup() }
        let (_, w) = await makeWizard(h)
        w.positions = 3
        await w.playLevelCheck()
        await w.measureNextPosition()
        h.audio.behaviour = withMode(PEQFilter(kind: .peaking, frequency: 70, gainDB: 14, q: 4))     // a room mode here
        await w.measureNextPosition()
        h.audio.behaviour = withMode(PEQFilter(kind: .highShelf, frequency: 6000, gainDB: -12, q: 0.7)) // mic aimed differently
        await w.measureNextPosition()
        h.audio.behaviour = clean

        XCTAssertEqual(w.spotState(3), .flagged)
        XCTAssertEqual(w.spotState(2), .measured, "bass differences are never flagged")
        let notes3 = w.consistencyNotes(spot: 3).joined()
        XCTAssertTrue(notes3.contains("pointing the same way"), notes3)
        let notes2 = w.consistencyNotes(spot: 2).joined()
        XCTAssertTrue(notes2.contains("normal for bass"), notes2)
        XCTAssertFalse(notes2.contains("pointing"), notes2)
        XCTAssertTrue(w.positionOverlayPlot()?.traces.contains { $0.label == "Position 3 (check)" } == true)

        await w.redoPosition(3)
        XCTAssertEqual(w.spotState(3), .measured, "redone with the mic aimed right")
        XCTAssertTrue(w.consistencyNotes(spot: 3).allSatisfy { !$0.contains("pointing") })
    }

    func testMicAimHintFollowsTheCalibrationOrientation() async throws {
        let h = try Harness(audio: clean); defer { h.cleanup() }
        let (_, w) = await makeWizard(h)
        XCTAssertTrue(w.micAimHint.contains("No calibration file"), w.micAimHint)
        let body = "20\t-1.5\n1000\t0.0\n20000\t-0.6\n"
        for (name, expected) in [("UMIK 90deg.txt", "ceiling"), ("UMIK 0deg.txt", "0° calibration"), ("plain.txt", "doesn't say")] {
            let url = h.root.appendingPathComponent(name)
            try body.write(to: url, atomically: true, encoding: .utf8)
            w.importMicCal(from: url)
            XCTAssertTrue(w.micAimHint.contains(expected), "\(name): \(w.micAimHint)")
        }
        w.calibrationMode = .leftRight
        XCTAssertTrue(w.micAimHint.contains("doesn't say"))
    }

    func testSnapshotKeepsEveryPositionAndRetargetUsesTheAverage() async throws {
        let h = try Harness(audio: clean); defer { h.cleanup() }
        h.audio.speakers = [0: (0, PEQFilter(kind: .peaking, frequency: 150, gainDB: 8, q: 4))]
        let (app, w) = await makeWizard(h)
        w.positions = 3
        await w.playLevelCheck()
        for _ in 0..<3 { await w.measureNextPosition() }
        w.dropPosition(2)
        w.continueToResult()
        await w.runFit()
        w.profileName = "Desk"
        w.saveProfile()
        let saved = try XCTUnwrap(w.savedProfile)
        let snap = try XCTUnwrap(saved.measurements.first)
        XCTAssertEqual(snap.raw, w.outcome?.response, "the average is still the fitted measurement")
        let pos = try XCTUnwrap(snap.positions)
        XCTAssertEqual(pos.map(\.spot), [1, 3])
        XCTAssertEqual(pos.map(\.label), ["Position 1 (centre)", "Position 3 (right)"])
        XCTAssertEqual(pos[0].raw.magnitudeDB, w.completed[0].response.magnitudeDB)
        XCTAssertNil(pos[0].raw.phaseDeg, "magnitude only")
        // Survives the store round trip, and T28 retargeting still refits the average.
        XCTAssertEqual(try app.store.load(id: saved.id).measurements.first?.positions, pos)
        let report = try await app.retargetProfile(id: saved.id, to: "room.bk-1974")
        XCTAssertEqual(report.basis, .measurement)
        XCTAssertEqual(app.profile(id: saved.id)?.measurements.first?.positions, pos)
    }

    func testLeftRightFlowRedoDropAndPerSpeakerPositions() async throws {
        let h = try Harness(audio: clean); defer { h.cleanup() }
        h.audio.speakers = [0: (0, PEQFilter(kind: .peaking, frequency: 120, gainDB: 8, q: 4)),
                            1: (-2, PEQFilter(kind: .peaking, frequency: 220, gainDB: 7, q: 4))]
        let (_, w) = await makeWizard(h)
        w.calibrationMode = .leftRight
        w.leftSpeakerChannel = 0
        w.rightSpeakerChannel = 1
        w.loopbackOutputChannel = 2
        w.loopbackChannel = 1
        w.positions = 3
        await w.playLevelCheck()
        await w.measureNextPosition()
        XCTAssertEqual(h.audio.requests.suffix(2).map(\.outputChannels), [[0, 2], [1, 2]], "left then right per position")
        XCTAssertEqual(w.takes.first?.right != nil, true)
        XCTAssertNotNil(w.rightOutcome, "right running average too")
        await w.measureNextPosition()
        await w.measureNextPosition()
        XCTAssertEqual(w.step, .measure)
        XCTAssertEqual(w.completedRight.count, 3)
        XCTAssertEqual(w.consistency(spot: 2).count, 2, "one check per speaker")
        XCTAssertNotNil(w.positionOverlayPlot(right: true))

        let calls = h.audio.callCount
        await w.redoPosition(2)
        XCTAssertEqual(h.audio.callCount, calls + 2, "a redo sweeps both speakers")
        w.dropPosition(3)
        XCTAssertEqual(w.outcome?.positions.count, 2)
        XCTAssertEqual(w.rightOutcome?.positions.count, 2)
        w.continueToResult()
        XCTAssertEqual(w.step, .result)
        await w.runFit()
        w.saveProfile()
        let p = try XCTUnwrap(w.savedProfile)
        XCTAssertEqual(p.measurements.map(\.channel), [.left, .right])
        XCTAssertEqual(p.measurements.map { $0.positions?.map(\.spot) ?? [] }, [[1, 2], [1, 2]])
        XCTAssertEqual(p.measurements[1].positions?[0].raw.magnitudeDB, w.completedRight[0].response.magnitudeDB)
    }

    func testConsistencyTextWording() {
        let bass = PositionConsistency(index: 0, trebleDeviationDB: 2, trebleFrequency: 4000, bassDeviationDB: -8.2,
                                       bassFrequency: 70, trebleFlagged: false, bassDiffers: true)
        let t = WizardAnalysis.consistencyText(bass, spot: 3) ?? ""
        XCTAssertTrue(t.contains("Position 3") && t.contains("8 dB") && t.contains("normal for bass"), t)
        let treble = PositionConsistency(index: 0, trebleDeviationDB: -7, trebleFrequency: 10_000, bassDeviationDB: 1,
                                         bassFrequency: 70, trebleFlagged: true, bassDiffers: false)
        let tt = WizardAnalysis.consistencyText(treble, spot: 2) ?? ""
        XCTAssertTrue(tt.contains("Above 1 kHz") && tt.contains("7 dB") && tt.contains("pointing the same way"), tt)
        XCTAssertNil(WizardAnalysis.consistencyText(PositionConsistency(index: 0, trebleDeviationDB: 1, trebleFrequency: 2000,
                                                                        bassDeviationDB: 3, bassFrequency: 80,
                                                                        trebleFlagged: false, bassDiffers: false), spot: 1))
    }
}

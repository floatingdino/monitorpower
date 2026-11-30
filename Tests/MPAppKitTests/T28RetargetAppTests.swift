import Foundation
import MPAudio
import MPCore
import MPCurves
import MPEngine
import MPFit
import MPProfile
import XCTest
@testable import MPAppKit

/// T28: the wizard stores what a refit needs; retargeting a saved profile equals a fresh wizard fit to the new
/// target (single, separate L/R, linked L/R); cached targets switch instantly; the editor's target picker and
/// the menu action; the engine picks the change up through the store; imports refuse clearly.
@MainActor
final class T28RetargetAppTests: XCTestCase {
    private let otherTarget = "room.bk-1974"

    private func makeWizard(_ h: Harness) async -> (AppModel, MeasurementWizardModel) {
        let app = await h.makeApp()
        let w = app.makeWizard()
        w.outputUID = Devices.virtualLoop.uid
        w.outputChannels = [0]
        w.inputUID = Devices.virtualLoop.uid
        w.inputChannel = 0
        w.targetID = TargetCurve.flat.id
        w.sweepDuration = 3
        w.maxFilters = 4
        return (app, w)
    }

    private func configureLeftRight(_ w: MeasurementWizardModel) {
        w.calibrationMode = .leftRight
        w.leftSpeakerChannel = 0
        w.rightSpeakerChannel = 1
        w.loopbackOutputChannel = 2
        w.loopbackChannel = 1
    }

    /// Fits the wizard's measurement to `targetID` and returns the EQ a fresh save would get.
    private func freshFit(_ w: MeasurementWizardModel, to targetID: String) async throws -> StereoEQ {
        w.targetID = targetID
        await w.runFit()
        let fit = try XCTUnwrap(w.fit)
        if let st = w.stereoFit {
            return StereoEQ(left: EQSettings(preampDB: st.leftPreampDB, filters: st.left.filters),
                            right: EQSettings(preampDB: st.rightPreampDB, filters: st.right.filters))
        }
        return StereoEQ(linked: EQSettings(preampDB: fit.preampDB, filters: fit.filters))
    }

    func testSingleRetargetEqualsFreshWizardFitAndSwitchesBackInstantly() async throws {
        let h = try Harness(audio: .loopback(gainDB: 20, noiseDBFS: -90, roomMode: nil)); defer { h.cleanup() }
        h.audio.speakers = [0: (0, PEQFilter(kind: .peaking, frequency: 150, gainDB: 8, q: 4))]
        let (app, w) = await makeWizard(h)
        w.positions = 2
        await w.playLevelCheck()
        await w.measureNextPosition()
        await w.measureNextPosition()
        w.continueToResult()  // T34: several positions stay on Measure until the user continues
        XCTAssertEqual(w.step, .result)
        await w.runFit()
        w.profileName = "Desk"
        w.saveProfile()
        let saved = try XCTUnwrap(w.savedProfile)
        // Stored: the averaged, mic-corrected measurement and the exact fit settings.
        let recipe = try XCTUnwrap(saved.fitRecipe)
        XCTAssertEqual(recipe.origin, .calibration)
        XCTAssertEqual(recipe.mode, .single)
        XCTAssertEqual(recipe.preset, "room")
        XCTAssertEqual(recipe.measurementIDs, [saved.measurements[0].id])
        XCTAssertEqual(saved.measurements[0].raw, w.outcome?.response)
        XCTAssertEqual(try ProfileRetargeting.settings(for: recipe), w.fitSettings)
        XCTAssertEqual(saved.instantTargetIDs, [TargetCurve.flat.id])
        let original = saved.stereoEQ

        let fresh = try await freshFit(w, to: otherTarget)
        let report = try await app.retargetProfile(id: saved.id, to: otherTarget)
        XCTAssertFalse(report.fromCache)
        XCTAssertEqual(report.basis, .measurement)
        let p = try XCTUnwrap(app.profile(id: saved.id))
        XCTAssertEqual(p.stereoEQ, fresh, "refit from the stored measurement == fresh fit")
        XCTAssertEqual(p.targetID, otherTarget)
        XCTAssertEqual(p.measurements[0].predictedCorrected, w.fit?.predicted)
        XCTAssertEqual(p.instantTargetIDs, [otherTarget, TargetCurve.flat.id])

        let back = try await app.retargetProfile(id: saved.id, to: TargetCurve.flat.id)
        XCTAssertTrue(back.fromCache)
        XCTAssertEqual(app.profile(id: saved.id)?.stereoEQ, original)
    }

    func testLeftRightSeparateAndLinkedRetargetEqualFreshFits() async throws {
        let h = try Harness(audio: .loopback(gainDB: 20, noiseDBFS: -90, roomMode: nil)); defer { h.cleanup() }
        h.audio.speakers = [0: (0, PEQFilter(kind: .peaking, frequency: 120, gainDB: 8, q: 4)),
                            1: (-2, PEQFilter(kind: .peaking, frequency: 220, gainDB: 7, q: 4))]
        let (app, w) = await makeWizard(h)
        configureLeftRight(w)
        await w.playLevelCheck()
        await w.measureNextPosition()
        XCTAssertEqual(w.step, .result)
        for mode in [StereoFit.Mode.separate, .linked] {
            w.stereoFitMode = mode
            w.targetID = TargetCurve.flat.id
            await w.runFit()
            w.profileName = "LR \(mode)"
            w.saveProfile()
            let saved = try XCTUnwrap(w.savedProfile)
            XCTAssertEqual(saved.fitRecipe?.mode.rawValue, mode.rawValue)
            XCTAssertEqual(saved.fitRecipe?.measurementIDs, saved.measurements.map(\.id))
            XCTAssertEqual(saved.measurements.map(\.raw), [w.outcome?.response, w.rightOutcome?.response].compactMap { $0 })
            let fresh = try await freshFit(w, to: otherTarget)
            try await app.retargetProfile(id: saved.id, to: otherTarget)
            let p = try XCTUnwrap(app.profile(id: saved.id))
            XCTAssertEqual(p.stereoEQ, fresh, "\(mode)")
            XCTAssertEqual(p.measurements.map(\.predictedCorrected), [w.stereoFit?.left.predicted, w.stereoFit?.right.predicted])
        }
    }

    func testEditorPickerMenuActionAndEnginePickup() async throws {
        let h = try Harness(audio: .loopback(gainDB: 20, noiseDBFS: -90, roomMode: nil)); defer { h.cleanup() }
        h.audio.speakers = [0: (0, PEQFilter(kind: .peaking, frequency: 300, gainDB: 6, q: 3))]
        let (app, w) = await makeWizard(h)
        await w.playLevelCheck()
        await w.measureNextPosition()
        await w.runFit()
        w.saveProfile()
        let id = try XCTUnwrap(w.savedProfile?.id)
        app.assignToCurrentOutput(id)
        app.settings.update { $0.introAcknowledged = true }
        await app.setEngineEnabled(true)
        await waitUntil { app.engineStatus.isRunning }
        XCTAssertEqual(app.activeProfile?.profile?.id, id)

        let m = app.makeProfileManager()
        m.selectedProfileID = id
        let choices = m.targetChoices
        XCTAssertEqual(choices.first?.id, TargetCurve.flat.id)
        XCTAssertTrue(choices.first?.isActive == true && choices.first?.isInstant == true)
        XCTAssertTrue(choices.contains { $0.id == otherTarget && !$0.isInstant && $0.isAvailable })
        XCTAssertFalse(choices.contains { $0.id.hasPrefix("headphone.") }, "speaker profiles offer room targets")
        XCTAssertTrue(m.retargetNote?.contains("calibration's settings") == true, m.retargetNote ?? "")

        // Unsaved edits block the switch.
        m.setPreamp(-9)
        await m.retargetSelected(to: otherTarget)
        XCTAssertEqual(m.error?.title, "Save or revert your edits first")
        m.revertDraft()

        let appliedBefore = h.engine.appliedProfiles.count
        await m.retargetSelected(to: otherTarget)
        XCTAssertNil(m.error)
        XCTAssertTrue(m.notice?.contains("no new sweep") == true, m.notice ?? "")
        XCTAssertEqual(m.draft?.targetID, otherTarget)
        XCTAssertEqual(app.activeProfile?.profile?.targetID, otherTarget, "the resolver sees the new EQ")
        XCTAssertEqual(app.activeProfile?.profile?.filters, m.draft?.filters)
        XCTAssertGreaterThan(h.engine.appliedProfiles.count, appliedBefore, "the engine re-resolved through the store")
        XCTAssertEqual(h.engine.lastApplied, id)
        XCTAssertEqual(Set(m.targetChoices.filter(\.isInstant).map(\.id)), [TargetCurve.flat.id, otherTarget])

        // Menu: back to flat, instantly.
        await app.retargetActiveProfile(to: TargetCurve.flat.id)
        XCTAssertNil(app.error)
        XCTAssertEqual(app.activeProfile?.profile?.targetID, TargetCurve.flat.id)
        await m.retargetSelected(to: otherTarget)
        XCTAssertTrue(m.notice?.contains("instant") == true, m.notice ?? "")
    }

    func testImportedProfileRefusesAndAutoEqRefitMatchesHeadphoneRefit() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let imported = try app.save(Profile(name: "EQ file", kind: .headphones,
                                            filters: [PEQFilter(kind: .peaking, frequency: 1000, gainDB: -3, q: 1)], source: .importedFile))
        do {
            try await app.retargetProfile(id: imported.id, to: "headphone.harman-oe-2018")
            XCTFail("should refuse")
        } catch {
            XCTAssertTrue("\(error)".contains("can't be refitted"), "\(error)")
        }
        let m = app.makeProfileManager()
        m.selectedProfileID = imported.id
        XCTAssertTrue(m.targetChoices.allSatisfy { !$0.isAvailable || $0.isInstant })
        XCTAssertTrue(m.retargetNote?.contains("can't be refitted") == true)
        await m.retargetSelected(to: "headphone.harman-oe-2018")
        XCTAssertEqual(m.error?.title, "Couldn't switch the target")

        // AutoEq import with a raw curve: same as the headphone library's "Refit to my target".
        let raw = FrequencyResponse(frequencies: [20, 100, 1000, 3000, 10_000, 20_000], magnitudeDB: [-6, -2, 0, 6, 4, -8])
        var ae = Profile(name: "AE", kind: .headphones, filters: [PEQFilter(kind: .peaking, frequency: 3000, gainDB: -5, q: 2)],
                         measurements: [MeasurementSnapshot(raw: raw)], source: .importedAutoEq)
        ae = try app.save(ae)
        let target = try XCTUnwrap(app.targets.curve(id: "headphone.harman-oe-2018"))
        let expected = PEQFitter.fit(measurement: raw, target: target.response(on: raw.frequencies), config: .headphone) // = HeadphoneRefit.fit
        try await app.retargetProfile(id: ae.id, to: target.id)
        let p = try XCTUnwrap(app.profile(id: ae.id))
        XCTAssertEqual(p.filters, expected.filters)
        XCTAssertEqual(p.preampDB, expected.preampDB)
        XCTAssertEqual(p.cachedFit(for: Profile.originalTargetFitID)?.left.filters.first?.frequency, 3000, "AutoEq's own filters kept")
    }

    func testPreviewsIncludeTheRetargetedProfile() async throws {
        // MP_T28_PREVIEW_DIR keeps the PNGs for a visual check.
        let keep = ProcessInfo.processInfo.environment["MP_T28_PREVIEW_DIR"]
        let dir = keep.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("MPPreviewsT28-\(UUID().uuidString)", isDirectory: true)
        defer { if keep == nil { try? FileManager.default.removeItem(at: dir) } }
        let out = await PreviewRenderer.renderAll(to: dir)
        XCTAssertTrue(out.problems.isEmpty, "\(out.problems)")
        XCTAssertTrue(out.files.map(\.lastPathComponent).contains("more-profiles-retarget.png"))
    }
}

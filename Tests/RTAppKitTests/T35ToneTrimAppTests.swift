import Foundation
import RTCore
import RTFit
import RTProfile
import XCTest
@testable import RTAppKit

/// T35: menu and editor sliders reach the engine live and persist; RTFit's headroom helper sets the preamp; the
/// protected low roll-off of a stored measurement caps a bass boost; retargets keep the trims; exports include them.
@MainActor
final class T35ToneTrimAppTests: XCTestCase {
    private let fitted = [PEQFilter(kind: .peaking, frequency: 80, gainDB: 3, q: 2),
                          PEQFilter(kind: .peaking, frequency: 400, gainDB: -6, q: 3)]

    private func runningApp(_ h: Harness, profile: Profile) async throws -> (AppModel, Profile) {
        let app = await h.makeApp()
        let p = try app.save(profile)
        app.assignToCurrentOutput(p.id)
        app.settings.update { $0.introAcknowledged = true }
        await app.setEngineEnabled(true)
        await waitUntil { app.engineStatus.isRunning }
        XCTAssertEqual(app.activeProfile?.profile?.id, p.id)
        return (app, p)
    }

    /// A measured speaker whose bass rolls off (2nd-order high-pass at 50 Hz) with a stored recipe (room preset).
    private func measuredSpeaker() -> Profile {
        let grid = FrequencyGrid.logSpaced(fmin: 10, fmax: 20_000, pointsPerOctave: 48)
        let raw = FilterCascade.response(filters: [PEQFilter(kind: .highPass, frequency: 50, gainDB: 0, q: 0.707)],
                                         frequencies: grid, sampleRate: 48_000)
        let snap = MeasurementSnapshot(label: "MLP", raw: FrequencyResponse(frequencies: grid, magnitudeDB: raw.magnitudeDB))
        return Profile(name: "Bookshelf", kind: .speakers, filters: fitted, preampDB: -3.5, targetID: "room.flat",
                       measurements: [snap], source: .measured,
                       fitRecipe: FitRecipe(mode: .single, preset: "room", sampleRate: 48_000, usableRange: 10...20_000,
                                            measurementIDs: [snap.id]))
    }

    func testMenuSliderReachesTheEngineLiveAndPersists() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (app, p) = try await runningApp(h, profile: Profile(name: "Desk", kind: .speakers, filters: fitted, preampDB: -3.5))
        XCTAssertEqual(h.engine.renderedProfiles.last??.filters, fitted, "zero trims: rendered as stored")

        let before = h.engine.renderedProfiles.count
        app.setActiveTrim(bass: 3.2)   // snapped to the 0.5 dB slider step
        await waitUntil { h.engine.renderedProfiles.count > before }
        let stored = try XCTUnwrap(app.profile(id: p.id))
        XCTAssertEqual(stored.trims.bassDB, 3)
        XCTAssertEqual(stored.filters, fitted, "the stored fit is untouched")
        XCTAssertEqual(app.activeProfile?.profile?.trims.bassDB, 3, "menu shows the stored trims")
        let rendered = try XCTUnwrap(h.engine.renderedProfiles.last ?? nil)
        XCTAssertEqual(rendered.id, p.id)
        XCTAssertEqual(rendered.filters.last, PEQFilter(kind: .lowShelf, frequency: 160, gainDB: 3, q: 0.71))
        XCTAssertEqual(rendered.preampDB, ToneTrimming.effective(stored).preampDB)
        XCTAssertLessThan(rendered.preampDB, -3.5)
        XCTAssertTrue(rendered.trims.isZero)
        // Persisted in the profile file.
        XCTAssertEqual(try ProfileStore(directory: h.paths.support).load(id: p.id).trims, stored.trims)

        app.setActiveTrim(treble: -1.5)
        await waitUntil { h.engine.renderedProfiles.last??.filters.last?.kind == .highShelf }
        XCTAssertEqual(app.profile(id: p.id)?.trims, ToneTrims(bassDB: 3, trebleDB: -1.5))

        app.resetTrims(forProfile: p.id)
        await waitUntil { h.engine.renderedProfiles.last??.filters == fitted }
        XCTAssertEqual(h.engine.renderedProfiles.last??.preampDB, -3.5, "reset = the fitted correction exactly")
        XCTAssertTrue(app.profile(id: p.id)?.trims.isZero == true)
    }

    func testEditorSlidersApplyLiveWithoutDirtyingTheDraft() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let (app, p) = try await runningApp(h, profile: Profile(name: "Desk", kind: .speakers, filters: fitted, preampDB: -3.5))
        let m = app.makeProfileManager()
        m.selectedProfileID = p.id
        m.setPreamp(-8)   // an unsaved edit stays unsaved
        XCTAssertTrue(m.isDirty)
        m.setTrim(tilt: -1.7)   // snapped to the 0.5 dB slider step
        XCTAssertEqual(app.profile(id: p.id)?.trims.tiltDB, -1.5)
        m.setTrim(tilt: 0)
        m.setTrim(treble: 2)
        XCTAssertEqual(m.selectedTrims.trebleDB, 2)
        XCTAssertEqual(app.profile(id: p.id)?.trims.trebleDB, 2, "saved at once")
        XCTAssertEqual(app.profile(id: p.id)?.preampDB, -3.5, "the draft's unsaved preamp was not saved with it")
        await waitUntil { h.engine.renderedProfiles.last??.filters.last?.kind == .highShelf }
        m.saveDraft()
        XCTAssertEqual(app.profile(id: p.id)?.trims.trebleDB, 2, "saving the draft keeps the trims")
        XCTAssertEqual(app.profile(id: p.id)?.preampDB, -8)
        // Plots and headroom reflect the effective EQ.
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 24)
        XCTAssertEqual(m.draftHeadroomDB, ToneTrimming.effective(try XCTUnwrap(m.draft)).response(on: grid).magnitudeDB.max())
        m.resetTrims()
        XCTAssertTrue(app.profile(id: p.id)?.trims.isZero == true)
        XCTAssertNil(m.trimNote)
    }

    func testEffectiveUsesRTFitHeadroomHelper() {
        var p = Profile(name: "Desk", filters: fitted, preampDB: -3.5)
        p.trims = ToneTrims(bassDB: 6, trebleDB: 3)
        let e = ToneTrimming.effective(p)
        let shelves = p.trimShelves.filters
        let extra = max(0, PEQFitter.preamp(for: fitted, sampleRate: 48_000) - PEQFitter.preamp(for: fitted + shelves, sampleRate: 48_000))
        XCTAssertGreaterThan(extra, 0)
        XCTAssertEqual(e.preampDB, -3.5 - extra, accuracy: 1e-12)
        XCTAssertEqual(e.filters, fitted + shelves)
        p.trims = .zero
        XCTAssertEqual(ToneTrimming.effective(p), p)
    }

    func testStoredMeasurementCapsBassBoostAndImportsApplyAsIs() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let speaker = try app.save(measuredSpeaker())
        let edge = try XCTUnwrap(ToneTrimming.protectionEdge(for: speaker), "a measured roll-off is protected")
        XCTAssertGreaterThan(edge, 40)
        XCTAssertLessThan(edge, 160)
        let saved = try XCTUnwrap(app.setTrims(ToneTrims(bassDB: 6), forProfile: speaker.id))
        XCTAssertEqual(saved.trims.bassProtectionEdgeHz, edge)
        let shelves = saved.trimShelves
        XCTAssertTrue(shelves.bassLimitedByRolloff)
        XCTAssertNotNil(shelves.note)
        let below = FrequencyGrid.logSpaced(fmin: 5, fmax: edge, pointsPerOctave: 24)
        let maxBelow = FilterCascade.response(filters: shelves.filters, frequencies: below, sampleRate: 48_000).magnitudeDB.max()!
        XCTAssertLessThanOrEqual(maxBelow, ToneTrims.rolloffAllowanceDB + 0.01)

        let imported = try app.save(Profile(name: "EQ file", filters: fitted, preampDB: -3, source: .importedFile))
        XCTAssertNil(ToneTrimming.protectionEdge(for: imported))
        let t = try XCTUnwrap(app.setTrims(ToneTrims(bassDB: 6), forProfile: imported.id))
        XCTAssertNil(t.trims.bassProtectionEdgeHz)
        XCTAssertEqual(t.trimShelves.filters, [PEQFilter(kind: .lowShelf, frequency: 160, gainDB: 6, q: 0.71)])
    }

    func testRetargetKeepsTheTrims() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        var p = measuredSpeaker()
        p.stashActiveFit(name: "Flat")
        p.activateTargetFit(TargetFit(targetID: "room.bk-1974", targetName: "B&K", targetCurve: nil,
                                      left: EQSettings(preampDB: -2, filters: [PEQFilter(frequency: 900, gainDB: 2, q: 1)])))
        p.trims = ToneTrims(bassDB: -2, trebleDB: 1)
        p = try app.save(p)
        let r = try await app.retargetProfile(id: p.id, to: "room.flat")
        XCTAssertTrue(r.fromCache)
        let after = try XCTUnwrap(app.profile(id: p.id))
        XCTAssertEqual(after.targetID, "room.flat")
        XCTAssertEqual(after.filters, fitted)
        XCTAssertEqual(after.trims, p.trims, "trims are a layer, not part of the fit")
        XCTAssertEqual(ToneTrimming.effective(after).filters.count, fitted.count + 2)
    }

    func testExportIncludesTheShelvesWithTheRecomputedPreamp() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("T35-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var p = Profile(name: "Desk", filters: fitted, preampDB: -3.5)
        p.trims = ToneTrims(bassDB: 4, trebleDB: -2)
        let eff = ToneTrimming.effective(p)

        let apo = dir.appendingPathComponent("a.txt")
        try ProfileIO.export(p, as: .equalizerAPO, to: apo)
        let text = try String(contentsOf: apo, encoding: .utf8)
        XCTAssertTrue(text.contains("LSC Fc 160 Hz Gain 4 dB"), text)
        XCTAssertTrue(text.contains("HSC Fc 2500 Hz Gain -2 dB"), text)
        let parsed = try EqualizerAPOCodec.parse(text)
        XCTAssertEqual(parsed.eq.left.preampDB, eff.preampDB, accuracy: 0.006, "RTFit's preamp, not the fallback's")

        let yml = dir.appendingPathComponent("c.yml")
        try ProfileIO.export(p, as: .camillaDSP, to: yml)
        XCTAssertTrue(try String(contentsOf: yml, encoding: .utf8).contains("Lowshelf"))

        let native = dir.appendingPathComponent("n.rtprofile")
        try ProfileIO.export(p, as: .native, to: native)
        let back = try ProfileIO.importProfile(from: native).profile
        XCTAssertEqual(back.trims, p.trims, "native keeps trims as trims")
        XCTAssertEqual(back.filters, fitted)
    }
}

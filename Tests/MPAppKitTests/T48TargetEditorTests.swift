import Foundation
import MPCore
import MPCurves
import MPFit
import MPProfile
import XCTest
@testable import MPAppKit

/// T48: user targets in the library (stable ids, rename, duplicate, persistence, CSV), the editor model
/// (add/move/delete/undo/redo/nudge/limits/drag/reset/accessibility), refusing to delete a target in use, and retargeting
/// to a custom target == a fresh fit to the same curve (with its correction limit), tone trims untouched.
@MainActor
final class T48TargetEditorTests: XCTestCase {
    private let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 48)

    private var raw: FrequencyResponse {
        let filters = [PEQFilter(kind: .peaking, frequency: 120, gainDB: 7, q: 3), PEQFilter(kind: .peaking, frequency: 3000, gainDB: -4, q: 2),
                       PEQFilter(kind: .highShelf, frequency: 8000, gainDB: -3, q: 0.7)]
        return FilterCascade.response(filters: filters, frequencies: grid, sampleRate: 48_000)
    }

    private var settings: CalibrationFit.Settings {
        var cfg = FitConfig.room
        cfg.sampleRate = 48_000
        cfg.maxFilters = 5
        return CalibrationFit.Settings(mode: .single, config: cfg)
    }

    /// A measured single-channel profile fitted to flat, as a calibration would store it (measurement + recipe).
    private func measuredProfile() throws -> Profile {
        let snap = MeasurementSnapshot(label: "MLP", raw: raw)
        let o = try CalibrationFit.run(settings, left: raw, right: nil, target: { TargetCurve.flat.response(on: $0) })
        var p = Profile(name: "Desk", kind: .speakers, filters: o.left.filters, preampDB: o.leftPreampDB, targetID: TargetCurve.flat.id,
                        targetCurve: TargetCurve.flat.response(on: grid), measurements: [snap], source: .measured,
                        fitRecipe: ProfileRetargeting.recipe(settings: settings, preset: "room", usableRange: nil, measurementIDs: [snap.id]))
        p.stashActiveFit(name: "Flat")
        return p
    }

    private func nodes(_ pairs: [(Double, Double)]) -> [TargetNode] { pairs.map { TargetNode(frequency: $0.0, levelDB: $0.1) } }

    // MARK: Library

    func testUserTargetsPersistWithStableIDsRenameDuplicateAndOverwrite() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("T48Lib-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let lib = TargetLibrary(directory: dir)
        var t = EditableTarget(nodes: nodes([(20, 4), (105, 4.5), (2000, -1), (20_000, -3)]))
        t.correctionLimit = TargetCorrectionLimit(lowHz: 30, highHz: 16_000)
        let c = try lib.saveUserTarget(t, name: "Desk curve", sourceID: "room.harman-style", sourceName: "Harman-style in-room")
        XCTAssertTrue(c.id.hasPrefix(TargetLibrary.userTargetIDPrefix))
        XCTAssertTrue(lib.isEditorTarget(id: c.id))
        XCTAssertEqual(lib.editableTarget(id: c.id), t)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(TargetLibrary.fileName(for: c.id)).path))

        // Reloaded from disk: same curve, nodes and limit.
        let reloaded = TargetLibrary(directory: dir)
        XCTAssertEqual(reloaded.curve(id: c.id), c)
        XCTAssertTrue(reloaded.problems.isEmpty, "\(reloaded.problems)")

        // Rename keeps the id; names stay unique.
        let renamed = try lib.rename(id: c.id, to: "Living room")
        XCTAssertEqual(renamed.id, c.id)
        XCTAssertEqual(lib.curve(id: c.id)?.displayName, "Living room")
        // Overwrite in place (same id, new nodes, source remembered).
        t.nodes[1].levelDB = 6
        let over = try lib.saveUserTarget(t, name: "Living room", id: c.id)
        XCTAssertEqual(over.id, c.id)
        XCTAssertEqual(over.displayName, "Living room")
        XCTAssertEqual(over.editorData?.sourceID, "room.harman-style")
        XCTAssertEqual(lib.custom.filter { $0.id == c.id }.count, 1)

        // Duplicate: new id, same curve; duplicating a built-in makes an editable copy of it.
        let dup = try lib.duplicate(id: c.id)
        XCTAssertNotEqual(dup.id, c.id)
        XCTAssertEqual(dup.displayName, "Living room copy")
        XCTAssertEqual(lib.editableTarget(id: dup.id), t)
        let fromBuiltIn = try lib.duplicate(id: TargetCurve.harmanInRoom.id)
        XCTAssertEqual(fromBuiltIn.editorData?.sourceID, TargetCurve.harmanInRoom.id)
        XCTAssertTrue(lib.isEditorTarget(id: fromBuiltIn.id))

        // Built-ins can't be overwritten or renamed; invalid targets are refused.
        XCTAssertThrowsError(try lib.saveUserTarget(t, name: "x", id: TargetCurve.flat.id))
        XCTAssertThrowsError(try lib.rename(id: TargetCurve.flat.id, to: "x"))
        XCTAssertThrowsError(try lib.saveUserTarget(EditableTarget(nodes: nodes([(100, 30)])), name: "bad"))
        XCTAssertEqual(lib.uniqueName("Living room"), "Living room 2")
    }

    func testCSVExportImportsBackAsTheSameEditableTarget() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        var t = EditableTarget(nodes: nodes([(20, 2), (80, 5), (1000, 0), (12_000, -2.5), (20_000, -4)]))
        t.correctionLimit = TargetCorrectionLimit(lowHz: 25, highHz: 18_000)
        let c = try app.saveUserTarget(t, name: "Exported")
        let file = h.root.appendingPathComponent("Exported.csv")
        try app.targets.exportCSV(id: c.id).write(to: file, atomically: true, encoding: .utf8)
        let imported = try app.targets.importTarget(from: file)
        XCTAssertNotEqual(imported.id, c.id)
        XCTAssertEqual(imported.displayName, "Exported 2")
        XCTAssertEqual(app.targets.editableTarget(id: imported.id), t)
        // A built-in exports too, and its CSV is a plain table for any importer.
        let csv = try app.targets.exportCSV(id: TargetCurve.bk1974.id)
        XCTAssertNoThrow(try TargetCurve.parse(csv, id: "x", displayName: "x"))
        app.shutdown()
    }

    // MARK: Deleting

    func testDeletingATargetInUseIsRefused() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let custom = try app.saveUserTarget(EditableTarget(nodes: nodes([(20, 3), (20_000, -3)])), name: "Tilt")
        let p = try app.save(try measuredProfile())
        try await app.retargetProfile(id: p.id, to: custom.id)
        XCTAssertEqual(app.profile(id: p.id)?.targetID, custom.id)
        XCTAssertThrowsError(try app.removeTarget(id: custom.id)) { e in
            XCTAssertEqual(e as? TargetLibraryError, .inUse(id: custom.id, name: "Tilt", profiles: ["Desk"]))
            XCTAssertTrue((e as? LocalizedError)?.errorDescription?.contains("“Desk”") == true)
        }
        XCTAssertNotNil(app.targets.curve(id: custom.id))
        let manager = app.makeProfileManager()
        manager.removeTarget(custom.id)
        XCTAssertNotNil(manager.error, "the More window reports the refusal")
        XCTAssertNotNil(app.targets.curve(id: custom.id))

        // Only a cached fit left: deletion is allowed; the cached fit stays switchable from its stored curve.
        try await app.retargetProfile(id: p.id, to: TargetCurve.flat.id)
        XCTAssertEqual(app.profilesCachingTarget(custom.id).map(\.id), [p.id])
        try app.removeTarget(id: custom.id)
        XCTAssertNil(app.targets.curve(id: custom.id))
        XCTAssertEqual(h.trash.trashed.count, 1)
        let report = try await app.retargetProfile(id: p.id, to: custom.id)
        XCTAssertTrue(report.fromCache)
        app.shutdown()
    }

    // MARK: Retarget

    func testRetargetToCustomTargetEqualsFreshFitIncludingTheCorrectionLimit() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        var t = EditableTarget(nodes: nodes([(20, 5), (90, 4), (400, 0), (6000, -1.5), (20_000, -4)]))
        for limit in [nil, TargetCorrectionLimit(lowHz: 60, highHz: 9000)] {
            t.correctionLimit = limit
            let custom = try app.saveUserTarget(t, name: "Custom")
            let p = try app.save(try measuredProfile())
            try await app.retargetProfile(id: p.id, to: custom.id)
            let after = try XCTUnwrap(app.profile(id: p.id))
            var s = settings
            if let limit { s.config.fmin = max(s.config.fmin, limit.lowHz); s.config.fmax = min(s.config.fmax, limit.highHz) }
            let fresh = try CalibrationFit.run(s, left: raw, right: nil, target: { custom.response(on: $0) })
            XCTAssertEqual(after.stereoEQ, StereoEQ(linked: EQSettings(preampDB: fresh.leftPreampDB, filters: fresh.left.filters)),
                           "refit from the stored measurement == fresh fit (limit \(String(describing: limit)))")
            XCTAssertEqual(after.targetID, custom.id)
            XCTAssertEqual(after.fitRecipe, p.fitRecipe, "the recipe keeps its full band")
            if limit != nil {
                XCTAssertTrue(fresh.left.filters.allSatisfy { $0.frequency >= 60 && $0.frequency <= 9000 })
            }
        }
        app.shutdown()
    }

    func testEditorSaveAndUseRefitsTheProfileAndLeavesToneTrimsAlone() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let p = try app.save(try measuredProfile())
        app.setTrims(ToneTrims(bassDB: 2, trebleDB: -1), forProfile: p.id)
        let trims = try XCTUnwrap(app.profile(id: p.id)?.trims)
        let m = TargetEditorModel(app: app, targetID: TargetCurve.harmanInRoom.id, profileID: p.id)
        XCTAssertNil(m.editingID, "a built-in becomes a new custom target")
        XCTAssertEqual(m.sourceID, TargetCurve.harmanInRoom.id)
        XCTAssertTrue(m.canUseForProfile)
        XCTAssertNotNil(m.measurement)
        m.selection = 1
        m.nudgeLevel(up: true, step: .coarse)
        await m.updatePrediction()
        XCTAssertEqual(m.predictionRevision, m.revision)
        let predicted = try XCTUnwrap(m.prediction)
        XCTAssertNotNil(m.backgroundCurves().measured)
        XCTAssertNotNil(m.backgroundCurves().predicted)

        let ok = await m.saveAndUseForProfile()
        XCTAssertTrue(ok, m.error?.message ?? "")
        let id = try XCTUnwrap(m.editingID)
        let after = try XCTUnwrap(app.profile(id: p.id))
        XCTAssertEqual(after.targetID, id)
        XCTAssertEqual(after.trims, trims, "tone trims are a separate layer")
        XCTAssertEqual(after.measurements[0].predictedCorrected, predicted, "the live hint was the real refit")
        // Editing again overwrites the same target and refits (forced) — no stale cached fit.
        let m2 = TargetEditorModel(app: app, targetID: id, profileID: p.id)
        XCTAssertEqual(m2.editingID, id)
        m2.selection = 0
        m2.nudgeLevel(up: false, step: .coarse)
        let ok2 = await m2.saveAndUseForProfile()
        XCTAssertTrue(ok2)
        XCTAssertEqual(app.targets.custom.filter { $0.editorData != nil }.count, 1)
        XCTAssertNotEqual(app.profile(id: p.id)?.stereoEQ, after.stereoEQ)
        app.shutdown()
    }

    // MARK: Editor model

    func testEditorAddMoveDeleteUndoRedoNudgeAndLimits() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let m = TargetEditorModel(app: app, targetID: nil)
        XCTAssertEqual(m.nodes, EditableTarget.flat.nodes)
        XCTAssertEqual(m.sourceName, "Flat")
        XCTAssertFalse(m.canUseForProfile)
        XCTAssertFalse(m.canUndo)

        // Add on the curve, then at a level.
        XCTAssertEqual(m.addNode(frequency: 105), 1)
        XCTAssertEqual(m.nodes[1], TargetNode(frequency: 105, levelDB: 0))
        XCTAssertEqual(m.selection, 1)
        XCTAssertNil(m.addNode(frequency: 105.1), "too close to a node")
        XCTAssertNil(m.addNode(frequency: 10), "outside 20 Hz–20 kHz")
        XCTAssertEqual(m.addNode(frequency: 5000, levelDB: 30), 3)
        XCTAssertEqual(m.nodes[3].levelDB, 20, "clamped to +20 dB")

        // Nudge: 0.5 dB, fine 0.1, coarse 2; accessibility label.
        m.selection = 1
        m.nudgeLevel(up: true)
        m.nudgeLevel(up: true, step: .coarse)
        m.nudgeLevel(up: true, step: .fine)
        m.nudgeLevel(up: true, step: .fine)
        XCTAssertEqual(m.nodes[1].levelDB, 2.7, accuracy: 1e-9)
        m.nudgeLevel(up: true, step: .coarse)
        m.nudgeLevel(up: false)
        m.nudgeLevel(up: false)
        m.nudgeLevel(up: false, step: .fine)
        m.nudgeLevel(up: false, step: .fine)
        m.nudgeLevel(up: false, step: .fine)
        m.nudgeLevel(up: false, step: .fine)
        m.nudgeLevel(up: false, step: .fine)
        m.nudgeLevel(up: false, step: .fine)
        m.nudgeLevel(up: false, step: .fine)
        XCTAssertEqual(m.nodes[1].levelDB, 3.0, accuracy: 1e-9)
        m.moveNode(1, levelDB: 4.5)
        XCTAssertEqual(m.accessibilityLabel(forNode: 1), "Node 2, 105 Hz, +4.5 dB")
        m.moveNode(1, levelDB: -3)
        XCTAssertEqual(m.accessibilityLabel(forNode: 1), "Node 2, 105 Hz, −3.0 dB")
        m.moveNode(1, levelDB: 4.5)

        // Frequency nudge and moves stay between the neighbours (order never changes).
        m.nudgeFrequency(up: true)
        XCTAssertEqual(m.nodes[1].frequency, 105 * pow(2, 1.0 / 12), accuracy: 1e-9)
        m.moveNode(1, frequency: 50_000)
        XCTAssertLessThan(m.nodes[1].frequency, m.nodes[2].frequency)
        XCTAssertTrue(m.target.isValid)
        m.undo()
        XCTAssertEqual(m.nodes[1].frequency, 105 * pow(2, 1.0 / 12), accuracy: 1e-9)

        // Numeric entry may re-sort; duplicates refused.
        XCTAssertTrue(m.setNode(1, frequency: 2000, levelDB: 1))
        XCTAssertEqual(m.selection, 2)
        XCTAssertEqual(m.nodes[2], TargetNode(frequency: 2000, levelDB: 1))
        XCTAssertFalse(m.setNode(2, frequency: 1000, levelDB: 1), "onto another node")
        XCTAssertEqual(m.accessibilityLabel(forNode: 2), "Node 3, 2 kHz, +1.0 dB")

        // Delete, undo, redo.
        let before = m.nodes
        XCTAssertTrue(m.deleteNode())
        XCTAssertEqual(m.nodes.count, before.count - 1)
        m.undo()
        XCTAssertEqual(m.nodes, before)
        m.redo()
        XCTAssertEqual(m.nodes.count, before.count - 1)
        m.undo()

        // A drag is one undo step.
        let preDrag = m.nodes
        m.beginDrag(0)
        for k in 1...10 { m.moveNode(0, levelDB: Double(k)) }
        m.endDrag()
        XCTAssertEqual(m.nodes[0].levelDB, 10)
        m.undo()
        XCTAssertEqual(m.nodes, preDrag)

        // Limits.
        m.setLimit(enabled: true, lowHz: 30, highHz: 16_000)
        XCTAssertEqual(m.target.correctionLimit, TargetCorrectionLimit(lowHz: 30, highHz: 16_000))
        m.setLimit(enabled: true, highHz: 99_000)
        XCTAssertEqual(m.target.correctionLimit?.highHz, 20_000, "clamped")
        m.setLimit(enabled: true, lowHz: 19_000)
        XCTAssertFalse(m.canSave, "a 19–20 kHz limit is too narrow")
        XCTAssertFalse(m.problems.isEmpty)
        m.undo()
        XCTAssertTrue(m.canSave)
        m.setLimit(enabled: false)
        XCTAssertNil(m.target.correctionLimit)

        // Never fewer than two nodes.
        while m.nodes.count > 2 { XCTAssertTrue(m.deleteNode(0)) }
        XCTAssertFalse(m.deleteNode(0))

        // Selection helpers and reset.
        m.selection = nil
        m.selectAdjacent(forward: true)
        XCTAssertEqual(m.selection, 0)
        m.selectAdjacent(forward: false)
        XCTAssertEqual(m.selection, 1)
        XCTAssertTrue(m.isModified)
        m.resetToSource()
        XCTAssertEqual(m.nodes, EditableTarget.flat.nodes)
        XCTAssertFalse(m.isModified)
        m.undo()
        XCTAssertTrue(m.isModified)

        // Save creates a user target; the editor then edits it in place.
        m.name = "My curve"
        let saved = try m.save()
        XCTAssertEqual(m.editingID, saved.id)
        XCTAssertEqual(app.targets.editableTarget(id: saved.id), m.target)
        m.selection = 0
        m.nudgeLevel(up: true)
        let again = try m.save()
        XCTAssertEqual(again.id, saved.id)
        app.shutdown()
    }

    func testEditorImportsCSVAndOpensImportedTargetsAsNewCustomTargets() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let m = TargetEditorModel(app: app, targetID: TargetCurve.bk1974.id)
        XCTAssertNil(m.editingID)
        XCTAssertLessThan(m.nodes.count, 31)
        XCTAssertLessThanOrEqual(m.target.maxDeviation(from: TargetCurve.bk1974), 0.5)
        try m.importCSV("frequency,dB\n20,6\n200,6\n2000,0\n20000,0\n")
        XCTAssertEqual(m.target.level(at: 20), 6, accuracy: 0.3)
        XCTAssertTrue(m.canUndo)
        m.undo()
        XCTAssertEqual(m.nodes, EditableTarget(curve: TargetCurve.bk1974).nodes)
        XCTAssertThrowsError(try m.importCSV("nothing"))
        XCTAssertTrue(m.exportCSV().contains("# mp-node:"))
        app.shutdown()
    }

    // MARK: Previews

    func testTargetEditorPreviewsRender() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MPT48Previews-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let out = ProcessInfo.processInfo.environment["MP_T48_PREVIEW_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? root.appendingPathComponent("png", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let (env, _) = AppEnvironment.preview(root: root)
        let app = AppModel(environment: env)
        app.settings.update { $0.setupAssistantSeen = true }
        await app.launch()
        _ = try app.save(try measuredProfile())
        var written: [String] = []
        var failures: [String] = []
        let problems = await TargetEditorPreviews.render(app: app) { name, view, size, dark in
            do { _ = try PreviewRenderer.render(view, size: size, dark: dark, to: out.appendingPathComponent(name + ".png")); written.append(name) }
            catch { failures.append("\(name): \(error)") }
        }
        app.shutdown()
        XCTAssertEqual(problems, [])
        XCTAssertEqual(failures, [])
        XCTAssertEqual(written, TargetEditorPreviews.names)
        for n in written {
            let size = (try? FileManager.default.attributesOfItem(atPath: out.appendingPathComponent(n + ".png").path)[.size] as? Int) ?? 0
            XCTAssertGreaterThan(size, 10_000, n)
        }
    }
}

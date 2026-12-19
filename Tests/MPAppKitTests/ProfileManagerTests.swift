import Foundation
import MPCore
import MPCurves
import MPProfile
import XCTest
@testable import MPAppKit

@MainActor
final class ProfileManagerTests: XCTestCase {
    func richProfile() -> Profile {
        Profile(name: "Round trip", kind: .speakers, filters: [
            PEQFilter(kind: .peaking, frequency: 63.5, gainDB: -7.25, q: 5.5),
            PEQFilter(kind: .lowShelf, frequency: 105, gainDB: 3.5, q: 0.71),
            PEQFilter(kind: .highShelf, frequency: 9500, gainDB: -2, q: 0.7),
            PEQFilter(kind: .peaking, frequency: 2500, gainDB: 1.5, q: 1.2, enabled: false),
        ], preampDB: -3.6)
    }

    func assertSameEQ(_ a: Profile, _ b: Profile, tolerance: Double = 0.02, file: StaticString = #filePath, line: UInt = #line) {
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 12)
        let ra = a.response(on: grid).magnitudeDB, rb = b.response(on: grid).magnitudeDB
        let maxDiff = zip(ra, rb).map { abs($0 - $1) }.max() ?? 0
        XCTAssertLessThan(maxDiff, tolerance, "EQ responses differ by \(maxDiff) dB", file: file, line: line)
    }

    func testImportExportRoundTripsThroughViewModel() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let original = try app.save(richProfile())
        let m = app.makeProfileManager()
        for format in [ExportFormat.equalizerAPO, .camillaDSP, .native, .rew] {
            let url = h.root.appendingPathComponent(format.suggestedFileName(for: original))
            m.export(original.id, as: format, to: url)
            XCTAssertNil(m.error, "\(format): \(String(describing: m.error))")
            let imported = try XCTUnwrap(m.importProfile(from: url), "\(format): \(String(describing: m.error))")
            XCTAssertNotEqual(imported.id, original.id, "imports never overwrite (\(format))")
            if format == .rew {
                // REW text keeps disabled filters as OFF and the preamp line; compare enabled response.
                assertSameEQ(imported, original, tolerance: 0.05)
            } else {
                assertSameEQ(imported, original)
            }
            if format == .native { XCTAssertEqual(imported.name, original.name) }
        }
        XCTAssertEqual(app.profiles.count, 5)
    }

    func testFIRExportWritesWavAndImportIsRefused() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let p = try app.save(richProfile())
        let m = app.makeProfileManager()
        let url = h.root.appendingPathComponent("fir.wav")
        m.export(p.id, as: .firWAV, to: url)
        XCTAssertNil(m.error)
        let wav = try WAV.read(url: url)
        XCTAssertEqual(wav.frameCount, 32_768)
        XCTAssertNil(m.importProfile(from: url))
        XCTAssertTrue(m.error?.message.contains("exported but not imported") == true)
    }

    func testImportGarbageGivesReadableError() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let m = app.makeProfileManager()
        let url = h.root.appendingPathComponent("junk.txt")
        try "hello world\nnothing here".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertNil(m.importProfile(from: url))
        XCTAssertEqual(m.error?.title, "Couldn't import junk.txt")
        XCTAssertFalse(m.error?.message.isEmpty ?? true)
    }

    func testRenameDuplicateDelete() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let p = try app.save(richProfile(), assignTo: Devices.speakers.outputIdentity)
        let m = app.makeProfileManager()
        XCTAssertEqual(m.selectedProfileID, p.id)
        m.rename(p.id, to: "  Desk monitors ")
        XCTAssertEqual(app.profile(id: p.id)?.name, "Desk monitors")
        let copy = try XCTUnwrap(m.duplicate(p.id))
        XCTAssertEqual(copy.name, "Desk monitors copy")
        XCTAssertEqual(m.selectedProfileID, copy.id)
        m.delete(p.id)
        XCTAssertNil(m.error)
        XCTAssertEqual(h.trash.trashed.count, 1, "deleted via the Trash, recoverable")
        XCTAssertEqual(app.profiles.map(\.id), [copy.id])
        XCTAssertTrue(app.assignments.assignments.isEmpty)
    }

    func testManualPEQEditing() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let p = try app.save(richProfile())
        let m = app.makeProfileManager()

        m.addFilter()
        m.setFilter(4, PEQFilter(kind: .peaking, frequency: 1e9, gainDB: 99, q: 0))
        XCTAssertEqual(m.draft?.filters[4], PEQFilter(kind: .peaking, frequency: 23_000, gainDB: 20, q: 0.1), "values clamped")
        m.removeFilter(4)
        m.setPreamp(-6)
        XCTAssertTrue(m.isDirty)
        XCTAssertNotNil(m.draftPlot)

        m.saveDraft()
        XCTAssertFalse(m.isDirty)
        XCTAssertEqual(try app.store.load(id: p.id).preampDB, -6)

        m.setPreamp(-1)
        m.revertDraft()
        XCTAssertEqual(m.draft?.preampDB, -6)
    }

    func testUseNowSavesEditsThenAssignsToCurrentOutput() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let other = try app.save(Profile(name: "Other", kind: .speakers, source: .manual), assignTo: Devices.speakers.outputIdentity)
        let p = try app.save(richProfile())
        let m = app.makeProfileManager()
        XCTAssertEqual(m.selectedProfileID, other.id)
        XCTAssertTrue(m.isInUse)
        m.selectedProfileID = p.id
        XCTAssertFalse(m.isInUse)
        XCTAssertTrue(m.canUseNow)

        m.setPreamp(-6)
        XCTAssertTrue(m.isDirty)
        m.useNow()
        XCTAssertNil(m.error)
        XCTAssertFalse(m.isDirty, "unsaved edits are saved first")
        XCTAssertEqual(try app.store.load(id: p.id).preampDB, -6)
        XCTAssertEqual(app.activeProfile?.profile?.id, p.id, "assigned to the current output, as the menu's picker does")
        XCTAssertTrue(m.isInUse)
        XCTAssertNotNil(m.notice)
    }

    func testAssignmentEditing() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let p = try app.save(richProfile())
        let m = app.makeProfileManager()
        let builtIn = OutputIdentity(uid: "BuiltIn", name: "MacBook Speakers", dataSource: "Headphones")
        m.addAssignment(for: builtIn, dataSourceOnly: true)
        m.addAssignment(for: builtIn, dataSourceOnly: true)
        XCTAssertEqual(app.assignments.assignments.count, 1, "no duplicate rules")
        let match = app.assignments.assignments[0].match
        m.setProfile(p.id, for: match)
        XCTAssertEqual(app.assignments.assignments[0].profileID, p.id)
        m.setBypass(true, for: match)
        XCTAssertTrue(app.assignments.assignments[0].bypassed)
        m.setDefaultProfile(p.id)
        XCTAssertEqual(app.assignments.defaultProfileID, p.id)
        m.setGlobalBypass(true)
        XCTAssertTrue(app.assignments.globalBypass)
        m.removeAssignment(match)
        XCTAssertTrue(app.assignments.assignments.isEmpty)
    }

    func testTargetImportPersistsAndRemoveUsesTrash() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let m = app.makeProfileManager()
        let url = h.root.appendingPathComponent("My House Curve.csv")
        try "frequency,dB\n20,6\n200,2\n1000,0\n20000,-4\n".write(to: url, atomically: true, encoding: .utf8)
        m.importTarget(from: url)
        XCTAssertNil(m.error)
        let id = "custom.My House Curve"
        XCTAssertNotNil(app.targets.curve(id: id))
        XCTAssertFalse(app.targets.isBuiltIn(id: id))
        // A fresh library (next launch) sees it.
        let again = TargetLibrary(directory: h.paths.targets)
        XCTAssertEqual(again.curve(id: id)?.level(at: 1000) ?? 99, 0, accuracy: 1e-9)
        XCTAssertTrue(again.all.prefix(4).map(\.id) == ["flat", "room.harman-style", "room.bk-1974", "cinema.x-curve"])
        m.removeTarget(id)
        XCTAssertNil(app.targets.curve(id: id))
        XCTAssertEqual(h.trash.trashed.count, 1)
        m.removeTarget("flat")
        XCTAssertNotNil(m.error, "built-ins can't be removed")
    }

    func testCustomRoomTargetCanBeSaved() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let lib = TargetLibrary(directory: dir)
        let t = TargetLibrary.customRoomTarget(bassShelfDB: 5, tiltDBPerOctave: -1)
        try lib.save(t)
        XCTAssertEqual(TargetLibrary(directory: dir).curve(id: "room.custom")?.displayName, t.displayName)
        XCTAssertThrowsError(try lib.save(TargetCurve.flat))
    }

    func testMicCalImportAndRemove() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let m = app.makeProfileManager()
        let url = h.root.appendingPathComponent("EMM6.txt")
        try "\"*1000Hz -39.3\"\n20 -0.5\n1000 0\n20000 1.5\n".write(to: url, atomically: true, encoding: .utf8)
        m.importMicCal(from: url)
        XCTAssertNil(m.error, "\(String(describing: m.error))")
        XCTAssertEqual(app.micCals.entries.count, 1)
        m.importMicCal(from: url)
        XCTAssertEqual(app.micCals.entries.count, 1, "identical re-import is deduplicated")
        let id = app.micCals.entries[0].id
        app.settings.update { $0.micCalibrationByInputUID["usb-iface"] = id }
        XCTAssertEqual(m.inputs(using: id), [Devices.speakers.name])
        m.removeMicCal(id)
        XCTAssertTrue(app.micCals.entries.isEmpty)
        XCTAssertTrue(app.settings.settings.micCalibrationByInputUID.isEmpty)
        let bad = h.root.appendingPathComponent("bad.txt")
        try "not a calibration".write(to: bad, atomically: true, encoding: .utf8)
        m.importMicCal(from: bad)
        XCTAssertEqual(m.error?.title, "Couldn't read the calibration file")
    }

    func testLaunchAtLoginIsDeferredInDevelopment() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let m = app.makeProfileManager()
        m.setLaunchAtLogin(true)
        XCTAssertEqual(h.loginItem.calls, [true])
        XCTAssertTrue(app.settings.settings.launchAtLogin)
        XCTAssertEqual(m.loginItemMessage, "dev")
        // The real controller never registers without the opt-in flag.
        let real = LoginItemController(allowRegistration: false)
        if case .deferred = try real.setEnabled(true) {} else { XCTFail("must not register in development") }
    }

    func testDiagnosticsReportIsJSONWithoutProfileContents() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        _ = try app.save(richProfile())
        let m = app.makeProfileManager()
        let data = m.diagnosticsReport()
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNotNil(obj["engine"]); XCTAssertNotNil(obj["devices"]); XCTAssertNotNil(obj["permissions"])
        XCTAssertEqual((obj["profiles"] as? [String: Any])?["count"] as? Int, 1)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("63.5"), "no filter values in diagnostics")
        let url = h.root.appendingPathComponent("diag.json")
        m.exportDiagnostics(to: url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }
}

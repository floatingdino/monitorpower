import AppKit
import Foundation
import MPCore
import MPCurves
import MPProfile
import SwiftUI
import XCTest
@testable import MPAppKit

/// T37: the wizard keeps saved measurements in the output's history and shows a drift note on a changed room; the
/// History model (selection, overlay traces, difference, delete, "use as measurement and refit") on fakes; the
/// preview scene.
@MainActor
final class T37HistoryAppTests: XCTestCase {
    private func makeWizard(_ app: AppModel) -> MeasurementWizardModel {
        let w = app.makeWizard()
        w.outputUID = Devices.virtualLoop.uid
        w.outputChannels = [0]
        w.inputUID = Devices.virtualLoop.uid
        w.inputChannel = 0
        w.targetID = TargetCurve.flat.id
        w.sweepDuration = 3
        w.maxFilters = 4
        return w
    }

    /// Level check + one sweep → result.
    private func measure(_ w: MeasurementWizardModel) async {
        await w.playLevelCheck()
        await w.measureNextPosition()
        if w.step < .result { w.continueToResult() }
    }

    private func curve(level: Double = -20, bumps: [PEQFilter] = []) -> FrequencyResponse {
        let g = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 24)
        let r = FilterCascade.response(filters: bumps, frequencies: g, sampleRate: 48_000)
        return FrequencyResponse(frequencies: g, magnitudeDB: r.magnitudeDB.map { $0 + level })
    }

    func testWizardSaveRecordsHistoryAndDriftNoteOnAChangedRoom() async throws {
        let h = try Harness(audio: .loopback(gainDB: 20, noiseDBFS: -90, roomMode: nil)); defer { h.cleanup() }
        let app = await h.makeApp()
        let w = makeWizard(app)
        await measure(w)
        XCTAssertNil(w.driftNote, "nothing assigned yet")
        await w.runFit()
        w.saveProfile()
        let saved = try XCTUnwrap(w.savedProfile)
        let entries = app.historyStore.loadAll().entries
        XCTAssertEqual(entries.count, 1)
        let e = entries[0]
        XCTAssertEqual(e.origin, .wizard)
        XCTAssertEqual(e.output.deviceUID, Devices.virtualLoop.uid)
        XCTAssertNil(e.output.pair)
        XCTAssertEqual(e.outputChannels, [0])
        XCTAssertEqual(e.profileID, saved.id)
        XCTAssertEqual(e.curves.map(\.id), saved.measurements.map(\.id))
        XCTAssertEqual(e.sweep?.durationSeconds, 3)
        XCTAssertNotNil(e.quality?.verdict)
        XCTAssertTrue(e.curves[0].response.count > 10)
        XCTAssertTrue(app.historyStore.historyDirectory.path.hasPrefix(h.root.path), "never the real Application Support")
        XCTAssertNil(w.driftNote, "the saved profile was fitted to this very measurement")

        // Same room measured again: no drift. A new room mode: drift note in the wizard result.
        let again = makeWizard(app)
        await measure(again)
        XCTAssertNotNil(again.driftReport)
        XCTAssertNil(again.driftNote, again.driftReport?.summary ?? "")
        h.audio.behaviour = .loopback(gainDB: 20, noiseDBFS: -90, roomMode: PEQFilter(kind: .peaking, frequency: 300, gainDB: 9, q: 2))
        let moved = makeWizard(app)
        await measure(moved)
        let note = try XCTUnwrap(moved.driftNote, moved.driftReport?.summary ?? "no report")
        XCTAssertTrue(note.contains(MeasurementDrift.note), note)
        XCTAssertEqual(moved.driftReport?.profileID, saved.id)

        // The History model sees one output with that one entry (the migration doesn't duplicate it).
        let model = MeasurementHistoryModel(app: app)
        XCTAssertEqual(model.groups.count, 1)
        XCTAssertEqual(model.groups[0].entries.map(\.id), [e.id])
        XCTAssertEqual(model.groups[0].assignedProfile?.id, saved.id)
        XCTAssertNil(model.groups[0].driftNote)
    }

    func testModelSelectionOverlayDifferenceAndDelete() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let store = app.historyStore
        let out = HistoryOutput(deviceUID: Devices.speakers.uid, deviceName: Devices.speakers.name)
        let t0 = Date(timeIntervalSince1970: 1_900_000_000)
        func entry(_ hours: Double, _ r: FrequencyResponse, lr: FrequencyResponse? = nil) -> MeasurementHistoryEntry {
            let curves: [MeasurementHistoryEntry.Curve] = lr.map { [.init(channel: .left, response: r), .init(channel: .right, response: $0)] }
                ?? [.init(response: r)]
            return MeasurementHistoryEntry(date: t0.addingTimeInterval(hours * 3600), output: out, origin: .wizard,
                                           label: "Take \(Int(hours))", quality: .init(verdict: "pass", usableRange: 30...18_000), curves: curves)
        }
        let a = entry(0, curve()), b = entry(1, curve(level: -14, bumps: [PEQFilter(kind: .peaking, frequency: 80, gainDB: 8, q: 2)]))
        let c = entry(2, curve(level: -19), lr: curve(level: -21))
        let elsewhere = MeasurementHistoryEntry(date: t0, output: .unknown, origin: .profile, curves: [.init(response: curve())])
        for e in [a, b, c, elsewhere] { try store.save(e) }

        let m = MeasurementHistoryModel(app: app, store: store)
        XCTAssertEqual(m.groups.map(\.output.key), [out.key, HistoryOutput.unknown.key], "unassigned bucket last")
        XCTAssertEqual(m.selectedOutputKey, out.key)
        XCTAssertEqual(m.selectedGroup?.entries.map(\.id), [c.id, b.id, a.id])
        XCTAssertNil(m.overlayPlot)

        // One pick: that entry alone; two: A then B; a third replaces the older pick.
        m.toggleSelection(a.id)
        XCTAssertEqual(m.overlayPlot?.traces.count, 1)
        XCTAssertNil(m.differenceSummary)
        m.toggleSelection(b.id)
        XCTAssertEqual(m.selectionLetter(a.id), "A")
        XCTAssertEqual(m.selectionLetter(b.id), "B")
        let plot = try XCTUnwrap(m.overlayPlot)
        XCTAssertEqual(plot.traces.count, 2)
        XCTAssertEqual(plot.traces.map(\.role), [.measurement, .reference])
        XCTAssertTrue(plot.traces[0].label.hasPrefix("A · ") && plot.traces[1].label.hasPrefix("B · "), "\(plot.traces.map(\.label))")
        let styles = plot.seriesStyles
        XCTAssertNotEqual(styles[0].dash, styles[1].dash, "T40: distinct dash per trace")
        XCTAssertEqual(plot.usableRange, 30...18_000)
        // Each entry is level-aligned on its own: B's +6 dB recording level doesn't shift its curve.
        let aMid = try XCTUnwrap(plot.traces[0].points.first { $0.frequency > 900 && $0.frequency < 1100 }?.db)
        let bMid = try XCTUnwrap(plot.traces[1].points.first { $0.frequency > 900 && $0.frequency < 1100 }?.db)
        XCTAssertEqual(aMid, bMid, accuracy: 1.5)
        let diff = try XCTUnwrap(m.difference)
        XCTAssertTrue(diff.exceedsThreshold)
        XCTAssertTrue(m.differenceSummary?.hasPrefix("B vs A: max") == true, m.differenceSummary ?? "")

        m.toggleSelection(c.id)
        XCTAssertEqual(m.selection, [b.id, c.id])
        let lrPlot = try XCTUnwrap(m.overlayPlot)
        XCTAssertEqual(lrPlot.traces.count, 3, "B + C left + C right")
        XCTAssertEqual(Set(lrPlot.traces.map(\.label)).count, 3, "unique labels")
        XCTAssertEqual(Set(lrPlot.seriesStyles.map(\.dash)).count, 3)
        m.toggleSelection(c.id)
        XCTAssertEqual(m.selection, [b.id])

        // Changing the output clears the selection.
        m.select([b.id, c.id])
        m.selectedOutputKey = HistoryOutput.unknown.key
        XCTAssertTrue(m.selection.isEmpty)

        // Delete: to the (fake) Trash, gone from the model, not re-created.
        m.selectedOutputKey = out.key
        m.select([a.id, b.id])
        m.delete(a.id)
        XCTAssertEqual(h.trash.trashed.map(\.lastPathComponent), ["\(a.id.uuidString).json"])
        XCTAssertEqual(m.selection, [b.id])
        XCTAssertEqual(m.selectedGroup?.entries.count, 2)
        XCTAssertNotNil(m.notice)
        m.reload()
        XCTAssertNil(m.entry(id: a.id))
    }

    func testDriftInHistoryAndUseAsMeasurementRefits() async throws {
        let h = try Harness(audio: .loopback(gainDB: 20, noiseDBFS: -90, roomMode: nil)); defer { h.cleanup() }
        let app = await h.makeApp()
        let w = makeWizard(app)
        await measure(w)
        await w.runFit()
        w.saveProfile()
        let saved = try XCTUnwrap(w.savedProfile)
        let own = try XCTUnwrap(app.historyStore.loadAll().entries.first)
        // A later measurement of the same output with a big change in the corrected band.
        let raw = saved.measurements[0].raw
        let bump = FilterCascade.response(filters: [PEQFilter(kind: .peaking, frequency: 400, gainDB: 9, q: 2)], frequencies: raw.frequencies,
                                          sampleRate: 48_000)
        let changed = FrequencyResponse(frequencies: raw.frequencies, magnitudeDB: zip(raw.magnitudeDB, bump.magnitudeDB).map(+))
        let later = MeasurementHistoryEntry(date: own.date.addingTimeInterval(86_400), output: own.output, origin: .wizard,
                                            label: "Moved", curves: [.init(response: changed)])
        try app.historyStore.save(later)

        let m = MeasurementHistoryModel(app: app)
        let g = try XCTUnwrap(m.selectedGroup)
        XCTAssertEqual(g.entries.first?.id, later.id)
        XCTAssertTrue(g.driftNote?.contains("consider refitting") == true, g.drift?.summary ?? "no drift report")

        XCTAssertEqual(m.useCandidates(for: later.id).map(\.id), [saved.id])
        await m.useAsMeasurement(later.id, profileID: saved.id)
        XCTAssertNil(m.error, m.error?.message ?? "")
        let refitted = try XCTUnwrap(app.profile(id: saved.id))
        XCTAssertEqual(refitted.measurements.map(\.id), later.curves.map(\.id))
        XCTAssertEqual(refitted.fitRecipe?.measurementIDs, later.curves.map(\.id))
        XCTAssertNotEqual(refitted.filters, saved.filters, "refitted to the new measurement")
        XCTAssertEqual(refitted.targetID, saved.targetID)
        XCTAssertEqual(refitted.instantTargetIDs, [TargetCurve.flat.id], "stale fits of the old measurement dropped")
        // Now the latest entry *is* the profile's measurement: no drift note; the migration adds nothing new.
        XCTAssertNil(m.selectedGroup?.driftNote)
        XCTAssertEqual(app.historyStore.loadAll().entries.count, 2)
        // An entry with left/right curves can't become this single-fit profile's measurement.
        let lr = MeasurementHistoryEntry(date: own.date, output: own.output, origin: .wizard,
                                         curves: [.init(channel: .left, response: raw), .init(channel: .right, response: raw)])
        try app.historyStore.save(lr)
        m.reload()
        XCTAssertTrue(m.useCandidates(for: lr.id).isEmpty)
    }

    func testHistoryPreviewRenders() async throws {
        let h = try Harness(); defer { h.cleanup() }
        let app = await h.makeApp()
        let dir = h.root.appendingPathComponent("previews", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var names: [String] = []
        var failures: [String] = []
        let problems: [String] = HistoryPreviews.render(app: app) { (name: String, view: AnyView, size: CGSize, dark: Bool) in
            names.append(name)
            do { _ = try PreviewRenderer.render(view, size: size, dark: dark, to: dir.appendingPathComponent("\(name).png")) } catch {
                failures.append("\(name): \(error)")
            }
        }
        XCTAssertEqual(problems, [String]())
        XCTAssertEqual(failures, [String]())
        XCTAssertEqual(names, HistoryPreviews.names)
        for n in names { XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(n).png").path)) }
        // The More window has the History tab.
        let manager = app.makeProfileManager()
        XCTAssertNoThrow(try PreviewRenderer.render(MoreWindowView(manager: manager, initialTab: "history"), size: CGSize(width: 900, height: 700),
                                                    dark: false, to: dir.appendingPathComponent("more-history-tab.png")))
    }
}

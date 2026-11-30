import CoreGraphics
import Foundation
import MPCore
import MPProfile
import SwiftUI

/// Offscreen renders of the History tab (T37), called from `PreviewRenderer.renderAll`: two invented measurements of
/// the preview interface a month apart ("before / after moving the speaker") overlaid, with the difference summary.
@MainActor
enum HistoryPreviews {
    static let names = ["more-history", "more-history-dark"]

    /// A plausible room curve: a bass mode at `modeHz`, a dip, a treble droop, 48 points per octave.
    static func room(modeHz: Double, modeDB: Double, offset: Double = -20) -> FrequencyResponse {
        let grid = FrequencyGrid.logSpaced(fmin: 20, fmax: 20_000, pointsPerOctave: 48)
        let filters = [PEQFilter(kind: .peaking, frequency: modeHz, gainDB: modeDB, q: 5),
                       PEQFilter(kind: .peaking, frequency: 160, gainDB: -6, q: 3),
                       PEQFilter(kind: .highShelf, frequency: 9_000, gainDB: -3, q: 0.7),
                       PEQFilter(kind: .highPass, frequency: 40, gainDB: 0, q: 0.7)]
        let r = FilterCascade.response(filters: filters, frequencies: grid, sampleRate: 48_000)
        return FrequencyResponse(frequencies: grid, magnitudeDB: r.magnitudeDB.map { $0 + offset })
    }

    /// The two invented entries (older first).
    static func sampleEntries(output: HistoryOutput, now: Date) -> [MeasurementHistoryEntry] {
        let sweep = MeasurementHistoryEntry.Sweep(durationSeconds: 6, repeats: 2, levelDBFS: -30, sampleRate: 48_000)
        let before = MeasurementHistoryEntry(date: now.addingTimeInterval(-30 * 86_400), output: output, outputChannels: [0, 1],
                                             origin: .wizard, label: "3-position average", micCalibration: "EMM-6 1234567.txt",
                                             sweep: sweep, quality: .init(verdict: "pass", usableRange: 25...18_000),
                                             curves: [.init(label: "3-position average", response: room(modeHz: 55, modeDB: 9))])
        let after = MeasurementHistoryEntry(date: now.addingTimeInterval(-3600), output: output, outputChannels: [0, 1],
                                            origin: .wizard, label: "After moving the desk", micCalibration: "EMM-6 1234567.txt",
                                            sweep: sweep, quality: .init(verdict: "warn", usableRange: 30...18_000),
                                            curves: [.init(label: "After moving the desk", response: room(modeHz: 72, modeDB: 11, offset: -18))])
        return [before, after]
    }

    /// Writes the sample entries into `app`'s history, renders the tab, returns problems (empty = as expected).
    static func render(app: AppModel, save: (String, AnyView, CGSize, Bool) -> Void) -> [String] {
        var problems: [String] = []
        let store = app.historyStore
        let out = HistoryOutput(deviceUID: PreviewDevices.interface.uid, deviceName: PreviewDevices.interface.name)
        let entries = sampleEntries(output: out, now: app.environment.now())
        for e in entries {
            do { try store.save(e) } catch { problems.append("history preview: \(error)") }
        }
        let model = MeasurementHistoryModel(app: app, store: store)
        model.selectedOutputKey = out.key
        model.select(entries.map(\.id))
        if model.overlayPlot?.traces.count != 2 { problems.append("history preview: overlay has \(model.overlayPlot?.traces.count ?? 0) traces, expected 2") }
        if model.difference == nil { problems.append("history preview: no difference summary") }
        let size = CGSize(width: 900, height: 760)
        save(names[0], AnyView(HistoryView(model: model).padding(12)), size, false)
        save(names[1], AnyView(HistoryView(model: model).padding(12)), size, true)
        return problems
    }
}

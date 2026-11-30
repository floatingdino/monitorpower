import Foundation
import MPCore
import MPMeasure
import MPProfile

// T37: the wizard's measurement history hook and drift note. Kept out of MeasurementWizardModel.swift so the wizard
// file only carries one call (`recordHistory()` after a successful save) and the view one line (`driftNote`).

extension MeasurementWizardModel {
    /// The output the wizard measures, as a history output: the device, its data source and — when the measured
    /// channels are one of the device's other stereo pairs (outputs 3–4, …) — that pair.
    public var historyOutput: HistoryOutput? {
        guard let d = outputDevice else { return nil }
        var pair = ChannelPair(channels: historyOutputChannels)
        if let p = pair, p == d.defaultPair || !ChannelPair.pairs(outputChannels: d.outputChannels).contains(p) { pair = nil }
        return HistoryOutput(deviceUID: d.uid, deviceName: d.name, dataSource: d.outputDataSource, pair: pair)
    }

    /// Output channels driven for the speaker(s) (loopback output excluded).
    var historyOutputChannels: [Int] { isLeftRight ? [leftSpeakerChannel, rightSpeakerChannel] : outputChannels.sorted() }

    /// The history entry for a profile this wizard just saved (its snapshots, sweep settings, mic, quality).
    public func historyEntry(for profile: Profile) -> MeasurementHistoryEntry? {
        guard let out = historyOutput, let o = outcome else { return nil }
        let all = o.positions + (rightOutcome?.positions ?? [])
        let worst = all.max { $0.quality.verdict < $1.quality.verdict }?.quality
        var usable = o.usableRange
        if isLeftRight, let a = o.usableRange, let b = rightOutcome?.usableRange {
            let lo = max(a.lowerBound, b.lowerBound), hi = min(a.upperBound, b.upperBound)
            usable = hi > lo ? lo...hi : nil
        }
        let quality = MeasurementHistoryEntry.Quality(verdict: worst?.verdict.name ?? o.verdict.name, usableRange: usable,
                                                      notes: Array((worst?.issues.map(\.message) ?? []).prefix(5)))
        let sweep = MeasurementHistoryEntry.Sweep(durationSeconds: sweepDuration, repeats: sweepRepeats, levelDBFS: levelDBFS,
                                                  sampleRate: o.sampleRate)
        var e = MeasurementHistoryEntry(profile: profile, output: out, origin: .wizard, date: app.environment.now(),
                                        outputChannels: historyOutputChannels, micCalibration: app.micCals.entry(id: micCalID)?.id,
                                        micCalibrationInverted: micCalInverted, inputDevice: inputDevice?.name, sweep: sweep,
                                        quality: quality)
        if e.label.isEmpty { e.label = o.positions.count > 1 ? "\(o.positions.count)-position average" : "Listening position" }
        return e
    }

    /// Keeps the just-saved profile's measurement in the history. Never blocks the save: a failure is ignored (the
    /// profile keeps its own snapshot, and the History tab picks it up through the migration).
    @discardableResult
    public func recordHistory() -> MeasurementHistoryEntry? {
        guard let p = savedProfile, let e = historyEntry(for: p) else { return nil }
        do { try app.historyStore.save(e); return e } catch { return nil }
    }

    /// The new measurement vs the measurement the output's assigned profile was fitted to (1/3-octave, level-aligned
    /// 200 Hz–2 kHz, inside the profile's corrected band). nil before a measurement or without an assigned measured
    /// profile.
    public var driftReport: MeasurementDrift.Report? {
        guard let o = outcome, let out = historyOutput, let profile = app.assignedProfile(for: out) else { return nil }
        var curves: [(channel: AudioChannel?, response: FrequencyResponse)] = [(isLeftRight ? .left : nil, o.response)]
        if isLeftRight, let r = rightOutcome { curves.append((.right, r.response)) }
        return MeasurementDrift.check(curves, against: profile)
    }

    /// "This measurement differs by up to 4.2 dB at 120 Hz … — consider refitting." when over 3 dB, else nil.
    public var driftNote: String? { driftReport?.driftNote }
}

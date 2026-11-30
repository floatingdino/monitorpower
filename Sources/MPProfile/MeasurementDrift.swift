import Foundation
import MPCore

/// T37: how much a measurement differs from another — the drift warning ("the room or speaker position seems to have
/// changed") and the History difference summary.
///
/// The rule: both curves 1/3-octave power-smoothed, level-aligned by their mean difference over 200 Hz–2 kHz
/// (log-frequency weighted), then the largest remaining |difference| inside the compared band (for the drift warning:
/// the profile's corrected band). More than `thresholdDB` (3 dB) is drift. Pure functions, no I/O.
public enum MeasurementDrift {
    /// Drift threshold, dB.
    public static let thresholdDB = 3.0
    /// Band whose mean level difference is removed before comparing.
    public static let alignmentBand: ClosedRange<Double> = 200...2000
    /// Smoothing applied to both curves (fraction of an octave).
    public static let smoothingOctaveFraction = 3
    /// The note shown with a drift warning.
    public static let note = "The room or speaker position seems to have changed — consider refitting."

    /// One comparison of two curves.
    public struct Comparison: Codable, Equatable, Sendable {
        /// Largest |difference| after level alignment, dB.
        public var maxDeviationDB: Double
        /// Where it occurs, Hz.
        public var maxDeviationFrequency: Double
        /// RMS difference after level alignment (log-frequency weighted), dB.
        public var rmsDeviationDB: Double
        /// Level difference removed (new − reference over the alignment band), dB.
        public var levelOffsetDB: Double
        /// The band compared (the requested band ∩ both curves' ranges), Hz.
        public var bandMin: Double
        public var bandMax: Double
        public var thresholdDB: Double

        public var exceedsThreshold: Bool { maxDeviationDB > thresholdDB }
    }

    /// One channel's comparison in a `Report`.
    public struct ChannelComparison: Codable, Equatable, Sendable {
        /// nil = together / unknown.
        public var channel: AudioChannel?
        public var comparison: Comparison
    }

    /// The comparison of a measurement (one or two channels) with a reference measurement.
    public struct Report: Codable, Equatable, Sendable {
        public var channels: [ChannelComparison]
        /// The profile whose fitted measurement was the reference (drift checks only).
        public var profileID: UUID?
        public var profileName: String?

        /// The channel with the largest deviation.
        public var worst: ChannelComparison? { channels.max { $0.comparison.maxDeviationDB < $1.comparison.maxDeviationDB } }
        public var exceedsThreshold: Bool { channels.contains { $0.comparison.exceedsThreshold } }

        /// "max 4.2 dB at 120 Hz (left), RMS 1.3 dB, level +0.8 dB, compared 40 Hz–16 kHz".
        public var summary: String {
            guard let w = worst else { return "Nothing to compare (the curves don't overlap)." }
            let c = w.comparison
            let ch = channels.count > 1 ? " (\(w.channel?.rawValue ?? "both"))" : ""
            return String(format: "max %.1f dB at %@%@, RMS %.1f dB, level %+.1f dB; compared %@–%@ (1/3-octave, level-aligned 200 Hz–2 kHz)",
                          c.maxDeviationDB, MeasurementDrift.hz(c.maxDeviationFrequency), ch, c.rmsDeviationDB, c.levelOffsetDB,
                          MeasurementDrift.hz(c.bandMin), MeasurementDrift.hz(c.bandMax))
        }

        /// The drift note when over the threshold, else nil.
        public var driftNote: String? {
            guard exceedsThreshold, let w = worst else { return nil }
            let what = profileName.map { " from the measurement “\($0)” was fitted to" } ?? ""
            return String(format: "This measurement differs by up to %.1f dB at %@%@. ", w.comparison.maxDeviationDB,
                          MeasurementDrift.hz(w.comparison.maxDeviationFrequency), what) + MeasurementDrift.note
        }
    }

    /// Compares `new` with `reference` over `band` (∩ both ranges). nil when the curves don't overlap there.
    public static func compare(_ new: FrequencyResponse, to reference: FrequencyResponse,
                               band: ClosedRange<Double> = 20...20_000, thresholdDB: Double = thresholdDB) -> Comparison? {
        guard new.count >= 2, reference.count >= 2 else { return nil }
        let n = new.smoothed(octaveFraction: smoothingOctaveFraction)
        let r = reference.smoothed(octaveFraction: smoothingOctaveFraction)
        guard let a = n.range, let b = r.range else { return nil }
        let lo = max(band.lowerBound, a.lowerBound, b.lowerBound), hi = min(band.upperBound, a.upperBound, b.upperBound)
        guard hi > lo else { return nil }
        // Level: mean difference over the alignment band (falls back to the compared band when they don't overlap).
        let offset = n.deviation(from: r, in: alignmentBand)?.mean ?? n.deviation(from: r, in: lo...hi)?.mean ?? 0
        guard let d = n.offset(by: -offset).deviation(from: r, in: lo...hi) else { return nil }
        return Comparison(maxDeviationDB: d.maxAbs, maxDeviationFrequency: d.maxAbsFrequency, rmsDeviationDB: d.rms,
                          levelOffsetDB: offset, bandMin: lo, bandMax: hi, thresholdDB: thresholdDB)
    }

    /// Compares curves channel by channel: same channel when both sides have it; a single curve on one side is
    /// compared with each curve of the other; a together curve against a left/right pair uses the pair's dB average.
    public static func compare(_ new: [(channel: AudioChannel?, response: FrequencyResponse)],
                               to reference: [(channel: AudioChannel?, response: FrequencyResponse)],
                               band: ClosedRange<Double> = 20...20_000, thresholdDB: Double = thresholdDB) -> Report {
        var out: [ChannelComparison] = []
        guard !new.isEmpty, !reference.isEmpty else { return Report(channels: []) }
        let refAverage: FrequencyResponse? = reference.count == 1 ? reference[0].response
            : FrequencyResponse.dbAverage(reference.map(\.response))
        for item in new {
            let ref: FrequencyResponse?
            if let ch = item.channel, let same = reference.first(where: { $0.channel == ch }) {
                ref = same.response
            } else if reference.count == 1 {
                ref = reference[0].response
            } else {
                ref = refAverage
            }
            guard let ref, let c = compare(item.response, to: ref, band: band, thresholdDB: thresholdDB) else { continue }
            out.append(ChannelComparison(channel: item.channel, comparison: c))
        }
        return Report(channels: out)
    }

    /// Compares two history entries over `band` (B − A: `b` is the "new" one).
    public static func compare(_ b: MeasurementHistoryEntry, to a: MeasurementHistoryEntry,
                               band: ClosedRange<Double> = 20...20_000) -> Report {
        compare(b.curves.map { ($0.channel, $0.response) }, to: a.curves.map { ($0.channel, $0.response) }, band: band)
    }

    // MARK: Drift against a profile

    /// The snapshots `profile` was fitted from: its fit recipe's measurements, else all stored measurements.
    public static func fittedMeasurements(of profile: Profile) -> [MeasurementSnapshot] {
        if let ids = profile.fitRecipe?.measurementIDs, !ids.isEmpty {
            let ms = ids.compactMap { id in profile.measurements.first { $0.id == id } }
            if !ms.isEmpty { return ms }
        }
        return profile.measurements
    }

    /// The band the profile corrects: its stored fit configuration's `fmin`…`fmax`, limited to the recorded usable
    /// range; else the usable range alone; else 20 Hz–20 kHz.
    public static func correctedBand(of profile: Profile) -> ClosedRange<Double> {
        var lo = 20.0, hi = 20_000.0
        if case .object(let cfg)? = profile.fitRecipe?.config {
            if case .number(let f)? = cfg["fmin"], f > 0 { lo = max(lo, f) }
            if case .number(let f)? = cfg["fmax"], f > 0 { hi = min(hi, f) }
        }
        if let u = profile.fitRecipe?.usableRange ?? profile.storedUsableRange {
            let l = max(lo, u.lowerBound), h = min(hi, u.upperBound)
            if h > l { lo = l; hi = h }
        }
        return lo...max(hi, lo * 1.001)
    }

    /// The drift check: `new` (per channel) vs the measurement `profile` was fitted to, within its corrected band.
    /// nil when the profile has no stored measurement or nothing overlaps.
    public static func check(_ new: [(channel: AudioChannel?, response: FrequencyResponse)], against profile: Profile,
                             thresholdDB: Double = thresholdDB) -> Report? {
        let ref = fittedMeasurements(of: profile)
        guard !ref.isEmpty, !new.isEmpty else { return nil }
        var r = compare(new, to: ref.map { ($0.channel, $0.raw) }, band: correctedBand(of: profile), thresholdDB: thresholdDB)
        guard !r.channels.isEmpty else { return nil }
        r.profileID = profile.id; r.profileName = profile.name
        return r
    }

    /// The drift check of a history entry. nil when it *is* the profile's fitted measurement (same curve ids).
    public static func check(_ entry: MeasurementHistoryEntry, against profile: Profile) -> Report? {
        let fitted = Set(fittedMeasurements(of: profile).map(\.id))
        if !fitted.isEmpty, Set(entry.curves.map(\.id)) == fitted { return nil }
        return check(entry.curves.map { ($0.channel, $0.response) }, against: profile)
    }

    static func hz(_ f: Double) -> String {
        f >= 1000 ? String(format: f >= 10_000 ? "%.0f kHz" : "%.1f kHz", f / 1000) : String(format: "%.0f Hz", f)
    }
}

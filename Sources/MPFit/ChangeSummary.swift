import Foundation
import MPCore

/// Plain-language summary of what a fit changes and what it deliberately leaves alone (T32), e.g.
/// "Bass peak at 50 Hz tamed by 4 dB; dip at 120 Hz left alone (room null — try moving the speaker)."
///
/// Built by the pure function ``make(for:maxChanges:maxLeftAlone:)`` from a `FitResult`.
public struct ChangeSummary: Codable, Equatable, Sendable {
    /// One clause of the summary.
    public struct Item: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable {
            /// A peak (response above the target) lowered by cuts.
            case peakReduced = "peak-reduced"
            /// A dip (response below the target) raised by boosts.
            case dipRaised = "dip-raised"
            /// A region deliberately left alone (see `region`).
            case leftAlone = "left-alone"
            /// Nothing needed changing.
            case unchanged
            /// T77: the overall balance tilted by a fitted tilt filter (`changeDB` = its total gain).
            case tilted
        }
        public var kind: Kind
        /// Frequency the clause is about (Hz).
        public var frequencyHz: Double
        /// Level change at `frequencyHz` (dB; negative = lowered). nil for left-alone / unchanged.
        public var changeDB: Double?
        /// Why a region was left alone (left-alone items), or `.boostLimited` on a dip-raised item whose dip a boost
        /// limit left short (T51).
        public var reason: FitRegion.Reason?
        /// The clause, lower-case start, no final full stop (e.g. "bass peak at 50 Hz tamed by 4 dB").
        public var text: String
    }

    /// Changes first (largest level change first), then regions left alone.
    public var items: [Item]
    /// The whole summary as one sentence (clauses joined with "; ", capitalised, full stop).
    public var text: String

    /// Smallest level change (dB) worth a clause.
    public static let minimumChangeDB = 1.0

    /// Summarises `fit`: groups adjacent filters less than 1/2 octave apart that act in the same
    /// direction, reports the largest level change each group makes (smoothed measurement vs
    /// predicted response, within the group's span ± 1/6 octave) and where, when at least
    /// ``minimumChangeDB``, then the protected regions (nulls, boost-limited spans (T51; merged into the
    /// clause of a dip they cut short), roll-off/edge guards, no-correction zone, outside-band parts at least
    /// 1/3 octave wide).
    /// Pure and deterministic.
    public static func make(for fit: FitResult, maxChanges: Int = 3, maxLeftAlone: Int = 3) -> ChangeSummary {
        var changes = [Item]()
        let enabled = fit.filters.filter { $0.enabled && abs($0.gainDB) > 1e-6 }
        // T77: a tilt changes the whole band's balance, not one peak or dip: its own clause.
        for t in enabled where t.kind == .tilt && abs(t.gainDB) >= minimumChangeDB {
            let amount = String(format: "%.0f dB", abs(t.gainDB).rounded())
            changes.append(Item(kind: .tilted, frequencyHz: t.frequency, changeDB: t.gainDB, reason: nil,
                                text: "balance tilted \(t.gainDB > 0 ? "brighter" : "darker") by \(amount) about \(FitRegion.hz(t.frequency))"))
        }
        let filters = enabled.filter { $0.kind != .tilt }.sorted { $0.frequency < $1.frequency }
        var groups = [[PEQFilter]]()
        for f in filters {
            if var last = groups.last, let prev = last.last, (prev.gainDB > 0) == (f.gainDB > 0),
               log2(f.frequency / prev.frequency) < 0.5 {
                last.append(f); groups[groups.count - 1] = last
            } else {
                groups.append([f])
            }
        }
        for g in groups {
            guard let strongest = g.max(by: { abs($0.gainDB) < abs($1.gainDB) }), let lowest = g.first, let highest = g.last else { continue }
            // Where the group changes the level most (the peak or dip itself, not a filter centre).
            let span = (lowest.frequency * pow(2, -1.0 / 6))...(highest.frequency * pow(2, 1.0 / 6))
            var f = strongest.frequency, change = 0.0
            for x in fit.predicted.frequencies where span.contains(x) {
                guard let b = fit.smoothedMeasurement.magnitude(at: x), let a = fit.predicted.magnitude(at: x),
                      a.isFinite, b.isFinite, (a - b < 0) == (strongest.gainDB < 0), abs(a - b) > abs(change) else { continue }
                f = x; change = a - b
            }
            guard abs(change) >= minimumChangeDB else { continue }
            let amount = String(format: "%.0f dB", abs(change).rounded())
            let area = areaWord(f)
            let text = change < 0 ? "\(area)peak at \(FitRegion.hz(f)) tamed by \(amount)"
                                  : "\(area)dip at \(FitRegion.hz(f)) lifted by \(amount)"
            changes.append(Item(kind: change < 0 ? .peakReduced : .dipRaised, frequencyHz: f, changeDB: change,
                                reason: nil, text: text))
        }
        changes.sort { abs($0.changeDB ?? 0) != abs($1.changeDB ?? 0) ? abs($0.changeDB ?? 0) > abs($1.changeDB ?? 0)
                                                                    : $0.frequencyHz < $1.frequencyHz }
        // Neighbouring groups working on the same peak or dip: keep the larger clause only.
        var distinct = [Item]()
        for c in changes where !distinct.contains(where: { $0.kind == c.kind && abs(log2($0.frequencyHz / c.frequencyHz)) < 0.5 }) {
            distinct.append(c)
        }
        changes = Array(distinct.prefix(max(maxChanges, 0)))

        var alone = [Item]()
        let regions = fit.leftAloneRegions
        // T51: a dip the fit lifted but a boost limit left short reads "lifted by 3 dB but left 2 dB short (…)" in
        // the change's own clause; other boost-limited regions (and the roll-off ramp zone, whose shortfall is at
        // its bottom edge, not at a dip) read "partly lifted, left 2 dB short (…)" or, when
        // the correction did not lift them, "left alone (…)".
        var limited = [Item]()
        for r in regions.filter({ $0.reason == .boostLimited }).sorted(by: { ($0.shortfallDB ?? 0) > ($1.shortfallDB ?? 0) }) {
            let short = String(format: "%.0f dB", max(r.shortfallDB ?? 0, 0).rounded())
            let near = (r.lowHz * pow(2, -1.0 / 3))...(r.highHz * pow(2, 1.0 / 3))
            if r.boostLimit != .rolloffRamp,
               let k = changes.firstIndex(where: { $0.kind == .dipRaised && $0.reason == nil && near.contains($0.frequencyHz) }) {
                changes[k].text += " but left \(short) short (\(r.shortReason))"
                changes[k].reason = .boostLimited
                continue
            }
            let f = r.frequencyHz ?? (r.lowHz * r.highHz).squareRoot()
            let text = r.isPartlyLifted ? "\(r.label) partly lifted, left \(short) short (\(r.shortReason))"
                                        : "\(r.label) left alone (\(r.shortReason))"
            limited.append(Item(kind: .leftAlone, frequencyHz: f, changeDB: nil, reason: r.reason, text: text))
        }
        // Nulls, deepest first; then boost-limited spans; then the edges.
        let nulls = regions.filter { $0.reason == .null }.sorted { ($0.depthDB ?? 0) < ($1.depthDB ?? 0) }
        for r in nulls {
            alone.append(Item(kind: .leftAlone, frequencyHz: r.frequencyHz ?? (r.lowHz * r.highHz).squareRoot(), changeDB: nil,
                              reason: r.reason, text: "\(r.label) left alone (\(r.shortReason))"))
        }
        alone += limited
        let edges = regions.filter { $0.reason != .null && $0.reason != .boostLimited && (!$0.isOutsideBand || $0.widthOctaves >= 1.0 / 3) }
        for r in edges {
            alone.append(Item(kind: .leftAlone, frequencyHz: r.frequencyHz ?? (r.lowHz * r.highHz).squareRoot(), changeDB: nil,
                              reason: r.reason, text: "\(r.label) left alone (\(r.shortReason))"))
        }
        alone = Array(alone.prefix(max(maxLeftAlone, 0)))

        var items = changes
        if changes.isEmpty {
            let text = fit.filters.isEmpty ? "no correction needed in the correctable band" : "only small refinements (under 1 dB)"
            items.append(Item(kind: .unchanged, frequencyHz: (fit.bandMin * fit.bandMax).squareRoot(), changeDB: nil,
                              reason: nil, text: text))
        }
        items += alone
        return ChangeSummary(items: items, text: sentence(items.map(\.text)))
    }

    /// "bass ", "", "treble " depending on the frequency.
    static func areaWord(_ f: Double) -> String {
        if f < 250 { return "bass " }
        if f >= 4000 { return "treble " }
        return ""
    }

    static func sentence(_ clauses: [String]) -> String {
        guard let first = clauses.first else { return "" }
        let joined = ([first.prefix(1).uppercased() + first.dropFirst()] + clauses.dropFirst()).joined(separator: "; ")
        return joined + "."
    }
}

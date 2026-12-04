import CoreGraphics
import Foundation

/// The log-frequency axis shared by every frequency plot (T74): response plots, the live spectrum, the target editor
/// and the Targets tab.
///
/// Grid lines follow the standard audio log axis: every 10 Hz from 20 to 100 Hz, every 100 Hz to 1 kHz, every 1 kHz to
/// 10 kHz, then 10 kHz (20 kHz is the plot's edge). Decades (100 Hz, 1 kHz, 10 kHz) are *major* (a slightly stronger
/// line). Labels are picked in tiers — 100/1k/10k, then the edges 20/20k, then 50/500/5k, then 200/2k — and a tier is
/// only shown when all its labels fit beside the ones already placed (the decades and the two edges are placed one by one), so labels never overlap and the set stays
/// symmetric across decades.
enum FrequencyAxis {
    static let domain: ClosedRange<Double> = 20...20_000

    struct Gridline: Equatable {
        var frequency: Double
        /// A decade (100 Hz, 1 kHz, 10 kHz): drawn a little stronger.
        var isMajor: Bool
    }

    /// Where a label sits relative to its frequency: centred, or (at the plot's edges) inside the plot.
    enum LabelAlignment: Equatable { case leading, center, trailing }

    struct Ticks: Equatable {
        var gridlines: [Gridline]
        /// Frequencies to label, ascending.
        var labels: [Double]
    }

    /// Label tiers in priority order (see the type's comment).
    static let labelTiers: [[Double]] = [[100, 1000, 10_000], [20, 20_000], [50, 500, 5000], [200, 2000]]

    /// Space kept between two neighbouring labels.
    static let labelGap: CGFloat = 6

    /// 1…9 × 10ⁿ inside `domain`, without the domain's own edges (the plot's border draws those).
    static func gridlines(domain: ClosedRange<Double> = domain) -> [Gridline] {
        var out: [Gridline] = []
        var decade = pow(10, floor(log10(domain.lowerBound)))
        while decade <= domain.upperBound {
            for m in 1...9 {
                let f = Double(m) * decade
                if f > domain.lowerBound * 1.0001 && f < domain.upperBound * 0.9999 {
                    out.append(Gridline(frequency: f, isMajor: m == 1))
                }
            }
            decade *= 10
        }
        return out
    }

    /// Edge labels sit inside the plot (leading at the low edge, trailing at the high edge); the others are centred.
    static func alignment(of f: Double, domain: ClosedRange<Double> = domain) -> LabelAlignment {
        if abs(f / domain.lowerBound - 1) < 1e-6 { return .leading }
        if abs(f / domain.upperBound - 1) < 1e-6 { return .trailing }
        return .center
    }

    /// Estimated width of a 9.5 pt monospaced-digit axis label ("20", "1k", "10k").
    static func estimatedLabelWidth(_ f: Double) -> CGFloat {
        CGFloat(Fmt.axisHz(f).count) * 5.8 + 1
    }

    /// The horizontal span a label covers on a plot `width` points wide.
    static func labelSpan(_ f: Double, width: CGFloat, domain: ClosedRange<Double> = domain,
                          labelWidth: (Double) -> CGFloat = estimatedLabelWidth) -> ClosedRange<CGFloat> {
        let x = position(of: f, domain: domain) * width, w = labelWidth(f)
        switch alignment(of: f, domain: domain) {
        case .leading: return x...(x + w)
        case .trailing: return (x - w)...x
        case .center: return (x - w / 2)...(x + w / 2)
        }
    }

    /// 0…1 across the axis.
    static func position(of f: Double, domain: ClosedRange<Double> = domain) -> CGFloat {
        CGFloat((log10(f) - log10(domain.lowerBound)) / (log10(domain.upperBound) - log10(domain.lowerBound)))
    }

    /// The labels that fit on a plot `width` points wide: tier by tier (the decades and the edges label by label), each
    /// later tier only when every one of its labels keeps `gap` from the labels already placed.
    static func labels(domain: ClosedRange<Double> = domain, width: CGFloat, gap: CGFloat = labelGap,
                       labelWidth: (Double) -> CGFloat = estimatedLabelWidth) -> [Double] {
        var placed: [(f: Double, span: ClosedRange<CGFloat>)] = []
        func fits(_ s: ClosedRange<CGFloat>, among others: [ClosedRange<CGFloat>]) -> Bool {
            others.allSatisfy { s.upperBound + gap <= $0.lowerBound || $0.upperBound + gap <= s.lowerBound }
        }
        for (i, tier) in labelTiers.enumerated() {
            let inDomain = tier.filter { $0 >= domain.lowerBound * 0.9999 && $0 <= domain.upperBound * 1.0001 }
            let spans = inDomain.map { (f: $0, span: labelSpan($0, width: width, domain: domain, labelWidth: labelWidth)) }
            if i <= 1 {   // decades, then each edge on its own
                for s in spans where fits(s.span, among: placed.map(\.span)) { placed.append(s) }
                continue
            }
            var trial = placed.map(\.span)
            var ok = true
            for s in spans {
                if !fits(s.span, among: trial) { ok = false; break }
                trial.append(s.span)
            }
            if ok { placed += spans }
        }
        return placed.map(\.f).sorted()
    }

    /// Grid lines and labels for a plot `width` points wide.
    static func ticks(domain: ClosedRange<Double> = domain, width: CGFloat,
                      labelWidth: (Double) -> CGFloat = estimatedLabelWidth) -> Ticks {
        Ticks(gridlines: gridlines(domain: domain), labels: labels(domain: domain, width: width, labelWidth: labelWidth))
    }
}

/// Maps between a plot's rectangle and its log-frequency / linear-dB values (T74; the crosshair, the live overlay).
struct PlotMapping: Equatable {
    var rect: CGRect
    var frequencyDomain: ClosedRange<Double> = FrequencyAxis.domain
    var dbRange: ClosedRange<Double>

    func x(_ f: Double) -> CGFloat { rect.minX + FrequencyAxis.position(of: f, domain: frequencyDomain) * rect.width }

    func frequency(atX x: CGFloat) -> Double {
        let t = Double((x - rect.minX) / max(rect.width, 1e-9))
        let lo = log10(frequencyDomain.lowerBound), hi = log10(frequencyDomain.upperBound)
        return pow(10, lo + t * (hi - lo))
    }

    func y(_ db: Double) -> CGFloat {
        let t = (db - dbRange.lowerBound) / (dbRange.upperBound - dbRange.lowerBound)
        return rect.maxY - CGFloat(t) * rect.height
    }

    func db(atY y: CGFloat) -> Double {
        let t = Double((rect.maxY - y) / max(rect.height, 1e-9))
        return dbRange.lowerBound + t * (dbRange.upperBound - dbRange.lowerBound)
    }

    func point(frequency f: Double, db: Double) -> CGPoint { CGPoint(x: x(f), y: y(db)) }

    func contains(_ p: CGPoint) -> Bool { rect.contains(p) }
}

/// Value logic of the hover crosshair (T74): curve values under the cursor, readout text, readout placement.
enum PlotCrosshair {
    /// A curve's level at `f`, interpolated linearly in log frequency; nil outside the curve's span.
    static func value(of points: [PlotPoint], at f: Double) -> Double? {
        guard let first = points.first, let last = points.last, f >= first.frequency, f <= last.frequency else { return nil }
        // Binary search for the first point at or above f.
        var lo = 0, hi = points.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if points[mid].frequency < f { lo = mid + 1 } else { hi = mid }
        }
        if lo == 0 || points[lo].frequency == f { return points[lo].db }
        let a = points[lo - 1], b = points[lo]
        let t = (log10(f) - log10(a.frequency)) / (log10(b.frequency) - log10(a.frequency))
        return a.db + t * (b.db - a.db)
    }

    /// "63 Hz", "250 Hz", "1.25 kHz", "12.5 kHz" (three significant figures from 100 Hz, whole hertz below).
    static func frequencyText(_ f: Double) -> String {
        if f < 99.5 { return String(format: "%.0f Hz", f) }
        let mag = pow(10, floor(log10(f)) - 2)
        let r = (f / mag).rounded() * mag
        if r < 1000 { return String(format: "%.0f Hz", r) }
        let k = r / 1000
        return k < 10 ? String(format: "%.2f kHz", k) : (k < 100 ? String(format: "%.1f kHz", k) : String(format: "%.0f kHz", k))
    }

    /// "−3.2 dB", "+1.0 dB", "0.0 dB" (rounded first, so −0.04 reads "0.0 dB", not "−0.0 dB").
    static func levelText(_ db: Double) -> String { Fmt.db((db * 10).rounded() / 10, decimals: 1) }

    /// Top-left corner of a readout of `size` next to `cursor`: above and to the right by default, flipped to the left
    /// near the right edge and below near the top, then kept inside `bounds` (inset by `margin`).
    static func readoutOrigin(cursor: CGPoint, size: CGSize, in bounds: CGRect, gap: CGFloat = 8, margin: CGFloat = 3) -> CGPoint {
        var x = cursor.x + gap
        if x + size.width > bounds.maxX - margin { x = cursor.x - gap - size.width }
        var y = cursor.y - gap - size.height
        if y < bounds.minY + margin { y = cursor.y + gap }
        x = min(max(x, bounds.minX + margin), max(bounds.minX + margin, bounds.maxX - margin - size.width))
        y = min(max(y, bounds.minY + margin), max(bounds.minY + margin, bounds.maxY - margin - size.height))
        return CGPoint(x: x, y: y)
    }
}

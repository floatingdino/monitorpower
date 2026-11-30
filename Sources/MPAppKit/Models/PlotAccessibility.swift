import Accessibility
import Foundation

/// Plain-language text summary of a response plot for VoiceOver (T40), generated from the drawn points.
///
/// Per curve, in plot order:
/// - Measured / predicted / verified / reference curves: the largest peak and dip relative to the target (or to the
///   plot's 0 dB level when there is no target), each when at least `featureThresholdDB`, then the widest stretch
///   (≥ `minSpanOctaves`) within the tightest of ±1/2/3 dB — "Measured: peaks +6 dB at 50 Hz, dips −7 dB at 120 Hz;
///   within ±1 dB of target from 200 Hz to 8 kHz". Only the trusted range is analysed when the plot has one.
/// - Target: its level at both ends ("Target: from +4 dB at 20 Hz to −3 dB at 20 kHz"), or "flat".
/// - Correction: the largest boost and cut ("Correction: boosts up to +4 dB at 60 Hz, cuts up to −8 dB at 120 Hz").
/// Then the trusted range and the regions left alone (T32).
public enum PlotSummary {
    public static let featureThresholdDB = 3.0
    public static let tolerancesDB: [Double] = [1, 2, 3]
    public static let minSpanOctaves = 1.0

    /// The whole summary: one sentence per curve, then trusted range and regions left alone.
    public static func text(for model: PlotModel) -> String {
        let target = model.traces.first { $0.role == .target }
        var sentences = model.traces.compactMap { t -> String? in
            guard !t.points.isEmpty else { return nil }
            return describe(t, target: t.role == .target ? nil : target, band: model.usableRange)
        }
        if sentences.isEmpty { sentences.append("No data") }
        if let r = model.usableRange {
            sentences.append((model.shadeUntrusted ? "Trustworthy from " : "Trusted range ") + Fmt.range(r))
        }
        for r in model.regions { sentences.append("Left alone by design: \(r.caption)") }
        return sentences.map { $0.hasSuffix(".") ? $0 : $0 + "." }.joined(separator: " ")
    }

    /// One curve's sentence, e.g. "Measured: peaks +6 dB at 50 Hz, dips −7 dB at 120 Hz; within ±1 dB of target from
    /// 200 Hz to 8 kHz". `target` is ignored for target and correction curves; `band` limits the analysis of
    /// measured-type curves.
    public static func describe(_ trace: PlotTrace, target: PlotTrace?, band: ClosedRange<Double>?) -> String {
        let pts = trace.points.filter { $0.db.isFinite }
        guard let first = pts.first, let last = pts.last else { return "\(trace.label): no data" }
        switch trace.role {
        case .target:
            let lo = pts.map(\.db).min()!, hi = pts.map(\.db).max()!
            if hi - lo < 1 { return "\(trace.label): flat" }
            return "\(trace.label): from \(db(first.db)) at \(hz(first.frequency)) to \(db(last.db)) at \(hz(last.frequency))"
        case .correction:
            let boost = pts.max { $0.db < $1.db }!, cut = pts.min { $0.db < $1.db }!
            var parts: [String] = []
            if boost.db >= 0.5 { parts.append("boosts up to \(db(boost.db)) at \(hz(boost.frequency))") }
            if cut.db <= -0.5 { parts.append("cuts up to \(db(cut.db)) at \(hz(cut.frequency))") }
            return "\(trace.label): " + (parts.isEmpty ? "flat" : parts.joined(separator: ", "))
        case .measurement, .predicted, .verification, .reference:
            let ref = target.map { interpolator($0.points) }
            var dev: [(f: Double, d: Double)] = []
            for p in pts where band.map({ $0.contains(p.frequency) }) ?? true {
                if let ref {
                    if let t = ref(p.frequency) { dev.append((p.frequency, p.db - t)) }
                } else {
                    dev.append((p.frequency, p.db))
                }
            }
            guard !dev.isEmpty else { return "\(trace.label): no data in range" }
            let of = ref == nil ? "" : " of target"
            var features: [String] = []
            let peak = dev.max { $0.d < $1.d }!, dip = dev.min { $0.d < $1.d }!
            if peak.d >= featureThresholdDB { features.append("peaks \(db(peak.d)) at \(hz(peak.f))") }
            if dip.d <= -featureThresholdDB { features.append("dips \(db(dip.d)) at \(hz(dip.f))") }
            var s = "\(trace.label): " + (features.isEmpty
                ? "no peaks or dips over \(Int(featureThresholdDB)) dB" + (ref == nil ? "" : " from target")
                : features.joined(separator: ", "))
            for tol in tolerancesDB {
                if let run = longestRun(dev, tolerance: tol), log2(run.upperBound / run.lowerBound) >= minSpanOctaves {
                    s += "; within ±\(Int(tol)) dB\(of) from \(hz(run.lowerBound)) to \(hz(run.upperBound))"
                    break
                }
            }
            return s
        }
    }

    /// Longest contiguous stretch (by octaves) where |d| ≤ tolerance, as a frequency range.
    static func longestRun(_ dev: [(f: Double, d: Double)], tolerance: Double) -> ClosedRange<Double>? {
        var best: ClosedRange<Double>?, start: Double?
        func close(_ end: Double) {
            guard let s = start else { return }
            if best == nil || log2(end / s) > log2(best!.upperBound / best!.lowerBound) { best = s...end }
            start = nil
        }
        var prev: Double?
        for p in dev {
            if abs(p.d) <= tolerance {
                if start == nil { start = p.f }
                prev = p.f
            } else if let e = prev, start != nil {
                close(e)
            }
        }
        if let e = prev, start != nil { close(e) }
        return best
    }

    /// Linear interpolation in log-frequency over `pts`; nil outside their range.
    static func interpolator(_ pts: [PlotPoint]) -> (Double) -> Double? {
        let p = pts.filter { $0.db.isFinite }
        return { f in
            guard let a = p.first, let b = p.last, f >= a.frequency * 0.999, f <= b.frequency * 1.001 else { return nil }
            guard let j = p.firstIndex(where: { $0.frequency >= f }) else { return b.db }
            if j == 0 { return a.db }
            let lo = p[j - 1], hi = p[j]
            let t = log(f / lo.frequency) / log(hi.frequency / lo.frequency)
            return lo.db + t * (hi.db - lo.db)
        }
    }

    /// "+6 dB", "−7 dB" (whole dB, real minus sign).
    static func db(_ v: Double) -> String {
        let r = v.rounded()
        return r == 0 ? "0 dB" : Fmt.db(r, decimals: 0)
    }

    /// Frequency rounded to two significant figures: "47 Hz", "120 Hz", "8.1 kHz".
    static func hz(_ f: Double) -> String {
        guard f > 0 else { return Fmt.hz(f) }
        let mag = pow(10, floor(log10(f)) - 1)
        return Fmt.hz(max((f / mag).rounded() * mag, 1))
    }
}

/// Audio Graph / VoiceOver chart descriptor for a response plot (T40).
public enum PlotAccessibility {
    /// Frequency on a log10 x axis (20 Hz–20 kHz), level in dB on a linear y axis (the plot's range), one continuous
    /// series per trace with its drawn points, and `PlotSummary` as the summary.
    public static func chartDescriptor(for model: PlotModel, title: String = "Frequency response") -> AXChartDescriptor {
        let x = AXNumericDataAxisDescriptor(title: "Frequency", range: PlotModel.frequencyDomain,
                                            gridlinePositions: PlotModel.axisFrequencies) { Fmt.hz($0) }
        x.scaleType = .log10
        let lo = model.dbRange.lowerBound, hi = model.dbRange.upperBound
        let grid = stride(from: (lo / 5).rounded(.up) * 5, through: hi, by: 5).map { $0 }
        let y = AXNumericDataAxisDescriptor(title: "Level", range: model.dbRange, gridlinePositions: grid) {
            Fmt.db($0, decimals: 1)
        }
        let series = model.traces.map { t in
            AXDataSeriesDescriptor(name: t.label, isContinuous: true,
                                   dataPoints: t.points.map { AXDataPoint(x: $0.frequency, y: $0.db) })
        }
        return AXChartDescriptor(title: title, summary: PlotSummary.text(for: model), xAxis: x, yAxis: y,
                                 additionalAxes: [], series: series)
    }
}

import Foundation
import MPCore
import MPFit

/// What a trace represents; decides colour and dash so traces stay distinguishable without colour.
public enum TraceRole: String, Sendable, CaseIterable {
    case measurement, target, predicted, correction, verification, reference
}

public struct PlotPoint: Identifiable, Equatable, Sendable {
    public var id: Int
    public var frequency: Double
    public var db: Double
}

/// One curve of a response plot, already decimated for drawing.
public struct PlotTrace: Identifiable, Equatable, Sendable {
    public var id: String { label }
    public var label: String
    public var role: TraceRole
    public var points: [PlotPoint]
    /// T40: the unsmoothed curve (already level-shifted, reduced by `compact`) that display smoothing is applied to;
    /// nil for curves that are not re-smoothed (targets, EQ curves, calibration files).
    public var source: FrequencyResponse?
    /// Display smoothing the points were drawn with (nil when the trace has no `source`).
    public var smoothing: DisplaySmoothing?
    var maxPoints: Int

    public init(label: String, role: TraceRole, response: FrequencyResponse, maxPoints: Int = 240) {
        self.label = label
        self.role = role
        self.maxPoints = maxPoints
        self.points = PlotModel.decimate(response, maxPoints: maxPoints)
    }

    /// A trace whose display smoothing can be changed (T40): `unsmoothed` is kept (see `compact`) and drawn with
    /// `smoothing`.
    public init(label: String, role: TraceRole, unsmoothed: FrequencyResponse, smoothing: DisplaySmoothing = .default,
                maxPoints: Int = 240) {
        self.label = label
        self.role = role
        self.maxPoints = maxPoints
        let src = Self.compact(unsmoothed)
        self.source = src
        self.smoothing = smoothing
        self.points = PlotModel.decimate(smoothing.apply(to: src), maxPoints: maxPoints)
    }

    /// This trace drawn with `smoothing` (unchanged when it has no `source`).
    public func displayed(with smoothing: DisplaySmoothing) -> PlotTrace {
        guard let src = source, smoothing != self.smoothing else { return self }
        var t = self
        t.smoothing = smoothing
        t.points = PlotModel.decimate(smoothing.apply(to: src), maxPoints: maxPoints)
        return t
    }

    /// Keeps a long response small enough to re-smooth on every redraw: limited to 14 Hz–28 kHz (half an octave of
    /// margin around the plot so edge bands stay complete) and, above 2048 points, power-smoothed to 1/48 octave
    /// and resampled at 96 points per octave. Shorter responses are only trimmed.
    public static func compact(_ r: FrequencyResponse) -> FrequencyResponse {
        guard let range = r.range else { return r }
        let lo = max(range.lowerBound, 14), hi = min(range.upperBound, 28_000)
        guard hi > lo else { return r }
        let inBand = r.frequencies.indices.filter { r.frequencies[$0] >= lo && r.frequencies[$0] <= hi }
        if inBand.count <= 2048 {
            if inBand.count == r.count { return r }
            return FrequencyResponse(frequencies: inBand.map { r.frequencies[$0] }, magnitudeDB: inBand.map { r.magnitudeDB[$0] })
        }
        let fine = r.smoothed(octaveFraction: 48)
        let grid = FrequencyGrid.logSpaced(fmin: lo, fmax: hi, pointsPerOctave: 96)
        return fine.resampled(to: grid) ?? fine
    }
}

/// A shaded span of a response plot with a one-line reason (T32: a region the fitter left alone).
public struct PlotRegion: Identifiable, Equatable, Sendable {
    public var id: String { "\(reason.rawValue)-\(lowHz)" }
    public var lowHz: Double
    public var highHz: Double
    public var reason: FitRegion.Reason
    /// The region's characteristic frequency (deepest point of a null, worst point of a boost-limited span).
    public var frequencyHz: Double? = nil
    /// Caption line, e.g. "Dip at 120 Hz: room null — try moving the speaker".
    public var caption: String

    public init(_ region: FitRegion) {
        lowHz = region.lowHz; highHz = region.highHz; reason = region.reason; frequencyHz = region.frequencyHz
        let label = region.label
        caption = label.prefix(1).uppercased() + label.dropFirst() + ": " + region.shortReason
    }
}

/// Data for `ResponsePlotView`: traces on a log-frequency axis (20 Hz–20 kHz), a dB range chosen
/// from the data, and optional shading for the trustworthy (usable) range.
public struct PlotModel: Equatable, Sendable {
    public static let frequencyDomain: ClosedRange<Double> = 20...20_000
    public static let axisFrequencies: [Double] = [20, 50, 100, 200, 500, 1000, 2000, 5000, 10_000, 20_000]

    public var traces: [PlotTrace]
    public var usableRange: ClosedRange<Double>?
    public var dbRange: ClosedRange<Double>
    /// Shade the frequencies *outside* `usableRange` (grey, "not trustworthy") instead of tinting the range itself.
    public var shadeUntrusted = false
    /// T32: regions the fitter left alone, shaded and captioned (outside-band regions are not listed: the
    /// trusted-range tint already shows them).
    public var regions: [PlotRegion] = []
    /// `dbRange` was picked from the data (re-picked when display smoothing changes) rather than given.
    public var dbRangeIsAutomatic = true

    /// This plot with `regions` shaded (inside the plotted span, outside-band regions dropped).
    public func withRegions(_ regions: [FitRegion]) -> PlotModel {
        var p = self
        p.regions = regions.filter { !$0.isOutsideBand && $0.highHz > Self.frequencyDomain.lowerBound && $0.lowHz < Self.frequencyDomain.upperBound }
            .map(PlotRegion.init)
        return p
    }

    public init(traces: [PlotTrace], usableRange: ClosedRange<Double>? = nil, dbRange: ClosedRange<Double>? = nil,
                shadeUntrusted: Bool = false) {
        self.traces = traces
        self.shadeUntrusted = shadeUntrusted
        self.usableRange = usableRange.map { max($0.lowerBound, 20)...min($0.upperBound, 20_000) }
        self.dbRange = dbRange ?? Self.autoRange(traces)
        self.dbRangeIsAutomatic = dbRange == nil
    }

    public var isEmpty: Bool { traces.allSatisfy { $0.points.isEmpty } }

    /// At least one trace can be re-smoothed for display (T40), so a smoothing selector makes sense.
    public var hasSmoothableTraces: Bool { traces.contains { $0.source != nil } }

    /// This plot with display smoothing `smoothing` applied to every trace that has a `source` (T40). Display only:
    /// nothing fitted or stored changes. An automatic dB range is re-picked for the new curves.
    public func displayed(with smoothing: DisplaySmoothing) -> PlotModel {
        guard hasSmoothableTraces else { return self }
        var p = self
        p.traces = traces.map { $0.displayed(with: smoothing) }
        if dbRangeIsAutomatic, p.traces != traces { p.dbRange = Self.autoRange(p.traces) }
        return p
    }

    /// The standard "measured vs target vs predicted" plot. Measured, predicted and verified curves keep their
    /// unsmoothed data for display smoothing (T40; drawn 1/6-octave smoothed until `displayed(with:)` says otherwise),
    /// everything is shifted so the measurement's 200 Hz–2 kHz mean is 0 dB, and the target is
    /// level-aligned to it over the same band.
    public static func response(raw: FrequencyResponse?, target: FrequencyResponse?, predicted: FrequencyResponse?,
                                correction: FrequencyResponse? = nil, verification: FrequencyResponse? = nil,
                                usableRange: ClosedRange<Double>? = nil) -> PlotModel {
        let band: ClosedRange<Double> = 200...2000
        let six = DisplaySmoothing.sixthOctave
        let rawC = raw.map(PlotTrace.compact)
        let ref = rawC.flatMap { six.apply(to: $0).meanLevel(in: band) } ?? predicted?.meanLevel(in: band) ?? 0
        var traces: [PlotTrace] = []
        if let r = rawC { traces.append(PlotTrace(label: "Measured", role: .measurement, unsmoothed: r.offset(by: -ref))) }
        if let t = target {
            let tl = t.meanLevel(in: band) ?? 0
            traces.append(PlotTrace(label: "Target", role: .target, response: t.offset(by: -tl)))
        }
        if let p = predicted {
            let pc = PlotTrace.compact(p)
            let off = raw == nil ? (six.apply(to: pc).meanLevel(in: band) ?? 0) : ref
            traces.append(PlotTrace(label: "Predicted", role: .predicted, unsmoothed: pc.offset(by: -off)))
        }
        if let v = verification {
            let vc = PlotTrace.compact(v)
            traces.append(PlotTrace(label: "Verified", role: .verification,
                                    unsmoothed: vc.offset(by: -(six.apply(to: vc).meanLevel(in: band) ?? 0))))
        }
        if let c = correction { traces.append(PlotTrace(label: "Correction", role: .correction, response: c)) }
        return PlotModel(traces: traces, usableRange: usableRange)
    }

    /// Left and right measurements on one plot (T23 separate L/R): both 1/6-octave smoothed and shifted by the
    /// left channel's 200 Hz–2 kHz mean (so a level difference stays visible), plus the target and optional
    /// predicted curves for each channel.
    public static func stereoResponse(left: FrequencyResponse, right: FrequencyResponse, target: FrequencyResponse?,
                                      predictedLeft: FrequencyResponse? = nil, predictedRight: FrequencyResponse? = nil,
                                      usableRange: ClosedRange<Double>? = nil) -> PlotModel {
        let band: ClosedRange<Double> = 200...2000
        let l = PlotTrace.compact(left), r = PlotTrace.compact(right)
        let ref = DisplaySmoothing.sixthOctave.apply(to: l).meanLevel(in: band) ?? 0
        var traces = [PlotTrace(label: "Left", role: .measurement, unsmoothed: l.offset(by: -ref)),
                      PlotTrace(label: "Right", role: .reference, unsmoothed: r.offset(by: -ref))]
        if let t = target { traces.append(PlotTrace(label: "Target", role: .target, response: t.offset(by: -(t.meanLevel(in: band) ?? 0)))) }
        if let p = predictedLeft {
            traces.append(PlotTrace(label: "Predicted L", role: .predicted, unsmoothed: p.offset(by: -ref)))
        }
        if let p = predictedRight {
            traces.append(PlotTrace(label: "Predicted R", role: .verification, unsmoothed: p.offset(by: -ref)))
        }
        return PlotModel(traces: traces, usableRange: usableRange)
    }

    /// A derived mic calibration (T26): the curve as written (held flat outside the trustworthy range) and the
    /// curve before holding (dotted), with the untrusted frequencies shaded. dB range at least ±6 dB around 0.
    public static func micCalibration(calibration: FrequencyResponse, unheld: FrequencyResponse?,
                                      trustedRange: ClosedRange<Double>) -> PlotModel {
        var traces = [PlotTrace(label: "Mic response (saved)", role: .measurement, response: calibration)]
        if let u = unheld { traces.append(PlotTrace(label: "Outside the trusted range, not used", role: .reference, response: u)) }
        var range = autoRange(traces)
        range = min(range.lowerBound, -10)...max(range.upperBound, 10)
        return PlotModel(traces: traces, usableRange: trustedRange, dbRange: range, shadeUntrusted: true)
    }

    /// A plot of just an EQ curve (e.g. a profile without a stored measurement).
    public static func correctionOnly(_ eq: FrequencyResponse, label: String = "Correction") -> PlotModel {
        PlotModel(traces: [PlotTrace(label: label, role: .correction, response: eq)],
                  dbRange: nil)
    }

    /// Picks a dB range covering the data in 20 Hz–20 kHz, rounded to 5 dB, at least 24 dB tall and at
    /// most 60 dB (centred on the data's median so one deep null can't squash everything).
    static func autoRange(_ traces: [PlotTrace]) -> ClosedRange<Double> {
        let values = traces.flatMap { $0.points.map(\.db) }.filter(\.isFinite).sorted()
        guard let lo0 = values.first, let hi0 = values.last else { return -15...15 }
        let median = values[values.count / 2]
        var lo = max(lo0, median - 30), hi = min(hi0, median + 30)
        lo = (lo / 5).rounded(.down) * 5 - 5
        hi = (hi / 5).rounded(.up) * 5 + 5
        if hi - lo < 24 {
            let mid = ((lo + hi) / 2 / 5).rounded() * 5
            lo = mid - 15; hi = mid + 15
        }
        return lo...hi
    }

    /// Resamples `r` to at most `maxPoints` log-spaced points inside 20 Hz–20 kHz.
    static func decimate(_ r: FrequencyResponse, maxPoints: Int) -> [PlotPoint] {
        guard let range = r.range else { return [] }
        let lo = max(range.lowerBound, frequencyDomain.lowerBound), hi = min(range.upperBound, frequencyDomain.upperBound)
        guard hi > lo else { return [] }
        let inBand = r.frequencies.filter { $0 >= lo && $0 <= hi }.count
        let grid: [Double]
        if inBand <= maxPoints {
            grid = r.frequencies.filter { $0 >= lo && $0 <= hi }
        } else {
            grid = FrequencyGrid.logSpaced(fmin: lo, fmax: hi, count: maxPoints)
        }
        return grid.enumerated().compactMap { i, f in
            guard let m = r.magnitude(at: f), m.isFinite else { return nil }
            return PlotPoint(id: i, frequency: f, db: m)
        }
    }
}

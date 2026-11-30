import AppKit
import Charts
import MPFit
import SwiftUI

extension RGB {
    var color: Color { Color(red: r, green: g, blue: b) }
    var nsColor: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: 1) }
}

extension SeriesStyle {
    /// The light or dark variant, resolved by the view's appearance.
    var color: Color {
        let l = light.nsColor, d = dark.nsColor
        return Color(nsColor: NSColor(name: nil) { ap in ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? d : l })
    }

    var stroke: StrokeStyle { StrokeStyle(lineWidth: lineWidth, lineCap: dash.isEmpty ? .butt : .round, dash: dash.map { CGFloat($0) }) }

    var symbol: BasicChartSymbolShape {
        switch marker {
        case .circle: return .circle
        case .square: return .square
        case .triangle: return .triangle
        case .diamond: return .diamond
        case .cross: return .cross
        case .pentagon: return .pentagon
        case .plus: return .plus
        case .asterisk: return .asterisk
        }
    }
}

extension TraceRole {
    /// Okabe–Ito based colour of the role's default style (colour-blind safe; light/dark variants).
    var color: Color { SeriesStyle.default(for: self).color }
    /// Dash pattern of the role's default style (every role has its own).
    var stroke: StrokeStyle { SeriesStyle.default(for: self).stroke }
}

/// Log-frequency response plot (20 Hz–20 kHz) with several traces, optional usable-range shading
/// and a legend. Each series has its own colour, dash pattern and marker (T40) so traces are distinguishable in both
/// appearances, without colour vision, and when two curves lie exactly on top of each other.
///
/// Accessibility (T40): the chart is one VoiceOver element with a text summary (`PlotSummary`) as its value and an
/// Audio Graph descriptor (`PlotAccessibility`). Display smoothing comes from `PlotDisplayPreferences` in the
/// environment (or local state) and is offered as a menu under non-compact plots with smoothable curves.
public struct ResponsePlotView: View {
    public let model: PlotModel
    public var compact: Bool
    public var showLegend: Bool

    @Environment(PlotDisplayPreferences.self) private var preferences: PlotDisplayPreferences?
    @State private var localSmoothing: DisplaySmoothing = .default

    public init(model: PlotModel, compact: Bool = false, showLegend: Bool = true) {
        self.model = model; self.compact = compact; self.showLegend = showLegend
    }

    private var smoothing: DisplaySmoothing { preferences?.smoothing ?? localSmoothing }

    private var smoothingBinding: Binding<DisplaySmoothing> {
        Binding(get: { smoothing }, set: { v in
            if let preferences { preferences.smoothing = v } else { localSmoothing = v }
        })
    }

    public var body: some View {
        let shown = model.displayed(with: smoothing)
        let styles = shown.seriesStyles
        VStack(alignment: .leading, spacing: 4) {
            chart(shown, styles)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Self.accessibilityLabel(shown))
                .accessibilityValue(PlotSummary.text(for: shown))
                .accessibilityChartDescriptor(ResponsePlotChartDescriptor(model: shown))
            if showLegend || (!compact && model.hasSmoothableTraces) {
                HStack(alignment: .top, spacing: 8) {
                    if showLegend {
                        VStack(alignment: .leading, spacing: 2) {
                            legend(shown, styles)
                            if !shown.regions.isEmpty { regionCaptions(shown) }
                        }
                        .accessibilityHidden(true)   // the chart element's summary already says all of this
                    }
                    Spacer(minLength: 0)
                    if !compact && model.hasSmoothableTraces { smoothingPicker }
                }
            }
        }
    }

    static func accessibilityLabel(_ m: PlotModel) -> String {
        let names = m.traces.map(\.label)
        return names.isEmpty ? "Frequency response plot" : "Frequency response plot: " + names.joined(separator: ", ")
    }

    private var smoothingPicker: some View {
        Picker("Smoothing", selection: smoothingBinding) {
            ForEach(DisplaySmoothing.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.menu)
        .controlSize(.small)
        .font(.caption2)
        .fixedSize()
        .help("Smoothing of the measured curves on this plot (display only; the fit and saved data don't change)")
        .accessibilityLabel("Plot smoothing")
        .accessibilityHint("Display only. Does not change the fit or saved data.")
    }

    private func chart(_ shown: PlotModel, _ styles: [SeriesStyle]) -> some View {
        let traces = Array(zip(shown.traces, styles).enumerated())
        return Chart {
            if let r = shown.usableRange, shown.shadeUntrusted {
                ForEach(untrustedSpans(r), id: \.lowerBound) { span in
                    RectangleMark(xStart: .value("From", span.lowerBound), xEnd: .value("To", span.upperBound),
                                  yStart: .value("Low", shown.dbRange.lowerBound), yEnd: .value("High", shown.dbRange.upperBound))
                        .foregroundStyle(Color.secondary.opacity(0.18))
                }
            } else if let r = shown.usableRange {
                RectangleMark(xStart: .value("From", r.lowerBound), xEnd: .value("To", r.upperBound),
                              yStart: .value("Low", shown.dbRange.lowerBound), yEnd: .value("High", shown.dbRange.upperBound))
                    .foregroundStyle(Color.green.opacity(0.08))
            }
            ForEach(shown.regions) { region in
                RectangleMark(xStart: .value("From", max(region.lowHz, PlotModel.frequencyDomain.lowerBound)),
                              xEnd: .value("To", min(region.highHz, PlotModel.frequencyDomain.upperBound)),
                              yStart: .value("Low", shown.dbRange.lowerBound), yEnd: .value("High", shown.dbRange.upperBound))
                    .foregroundStyle(Self.regionColor.opacity(region.reason == .null ? 0.09 : 0.16))
            }
            ForEach(traces, id: \.element.0.id) { index, pair in
                let (trace, style) = pair
                ForEach(trace.points) { p in
                    LineMark(x: .value("Frequency", p.frequency),
                             y: .value("Level", clamp(p.db, shown)),
                             series: .value("Trace", trace.label))
                        .foregroundStyle(style.color)
                        .lineStyle(style.stroke)
                        .interpolationMethod(.linear)
                }
                ForEach(Self.markerPoints(trace.points, series: index, of: traces.count, compact: compact)) { p in
                    PointMark(x: .value("Frequency", p.frequency), y: .value("Level", clamp(p.db, shown)))
                        .symbol(style.symbol)
                        .symbolSize(compact ? 10 : 22)
                        .foregroundStyle(style.color)
                }
            }
        }
        .chartXScale(domain: PlotModel.frequencyDomain, type: .log)
        .chartYScale(domain: shown.dbRange)
        .chartXAxis {
            AxisMarks(values: compact ? [20, 100, 1000, 10_000] : PlotModel.axisFrequencies) { v in
                AxisGridLine()
                AxisValueLabel { if let f = v.as(Double.self) { Text(Fmt.axisHz(f)) } }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .stride(by: compact ? 10 : 5)) { v in
                AxisGridLine()
                AxisValueLabel { if let d = v.as(Double.self) { Text(String(format: "%.0f", d)) } }
            }
        }
        .chartPlotStyle { $0.clipped() }
        .frame(minHeight: compact ? 110 : 220)
    }

    private func clamp(_ db: Double, _ m: PlotModel) -> Double { min(max(db, m.dbRange.lowerBound), m.dbRange.upperBound) }

    /// A few points per curve to carry its marker, staggered between series so markers of curves lying on top of
    /// each other don't coincide (about 8 per curve, 5 when compact).
    static func markerPoints(_ points: [PlotPoint], series: Int, of count: Int, compact: Bool) -> [PlotPoint] {
        guard points.count >= 4 else { return points }
        let perCurve = compact ? 5 : 8
        let step = max(points.count / perCurve, 2)
        let offset = (step * series / max(count, 1) + step / (2 * max(count, 1))) % step
        return stride(from: offset, to: points.count, by: step).map { points[$0] }
    }

    private func legend(_ shown: PlotModel, _ styles: [SeriesStyle]) -> some View {
        HStack(spacing: 12) {
            ForEach(Array(zip(shown.traces, styles)), id: \.0.id) { t, style in
                HStack(spacing: 4) {
                    ZStack {
                        Path { p in p.move(to: CGPoint(x: 0, y: 5)); p.addLine(to: CGPoint(x: 22, y: 5)) }
                            .stroke(style.color, style: style.stroke)
                        style.symbol.fill(style.color).frame(width: 7, height: 7)
                    }
                    .frame(width: 22, height: 10)
                    Text(t.label).font(.caption2).foregroundStyle(.secondary)
                }
            }
            if shown.usableRange != nil {
                HStack(spacing: 4) {
                    if shown.shadeUntrusted {
                        Rectangle().fill(Color.secondary.opacity(0.3)).frame(width: 12, height: 8)
                        Text("Not trustworthy").font(.caption2).foregroundStyle(.secondary)
                    } else {
                        Rectangle().fill(Color.green.opacity(0.18)).frame(width: 12, height: 8)
                        Text("Trusted range").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    /// Shade of regions left alone by design (T32): neutral grey-blue, distinct from the green trusted tint.
    static let regionColor = Color(red: 0.35, green: 0.40, blue: 0.55)

    /// Caption lines for the regions left alone: narrow dips (room nulls) share one line listing their frequencies,
    /// and so do spans the boost limits left short (T51); every other region gets its own. Kept short so the plot
    /// never grows a long list under it.
    static func regionCaptionLines(_ regions: [PlotRegion]) -> [String] {
        let nulls = regions.filter { $0.reason == .null }
        let limited = regions.filter { $0.reason == .boostLimited }
        var lines = regions.filter { $0.reason != .null && $0.reason != .boostLimited }.map(\.caption)
        if limited.count == 1 {
            lines.append(limited[0].caption)
        } else if limited.count > 1 {
            let shown = limited.prefix(6).map { FitRegion.hz($0.frequencyHz ?? ($0.lowHz * $0.highHz).squareRoot()) }.joined(separator: ", ")
            let more = limited.count > 6 ? " and \(limited.count - 6) more" : ""
            lines.append("\(limited.count) spans short of the target (\(shown)\(more)): they need more boost than the fit's limits allow")
        }
        if nulls.count == 1 {
            lines.append(nulls[0].caption)
        } else if nulls.count > 1 {
            let shown = nulls.prefix(6).map { FitRegion.hz(($0.lowHz * $0.highHz).squareRoot()) }.joined(separator: ", ")
            let more = nulls.count > 6 ? " and \(nulls.count - 6) more" : ""
            lines.append("\(nulls.count) narrow dips (\(shown)\(more)): room nulls — EQ can't fill them; try moving the speaker or mic")
        }
        return lines
    }

    /// The caption lines of the regions left alone, with the swatch used on the chart.
    private func regionCaptions(_ shown: PlotModel) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Self.regionCaptionLines(shown.regions), id: \.self) { line in
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Rectangle().fill(Self.regionColor.opacity(0.35)).frame(width: 12, height: 8)
                    Text("Left alone — \(line)").font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// The parts of the plotted 20 Hz–20 kHz span outside `trusted`.
    private func untrustedSpans(_ trusted: ClosedRange<Double>) -> [ClosedRange<Double>] {
        let d = PlotModel.frequencyDomain
        var out: [ClosedRange<Double>] = []
        if trusted.lowerBound > d.lowerBound * 1.001 { out.append(d.lowerBound...trusted.lowerBound) }
        if trusted.upperBound < d.upperBound * 0.999 { out.append(trusted.upperBound...d.upperBound) }
        return out
    }
}

/// Audio Graph support: hands VoiceOver the chart descriptor of the plot as drawn.
struct ResponsePlotChartDescriptor: AXChartDescriptorRepresentable {
    let model: PlotModel
    func makeChartDescriptor() -> AXChartDescriptor { PlotAccessibility.chartDescriptor(for: model) }
}

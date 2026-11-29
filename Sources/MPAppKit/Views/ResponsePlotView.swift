import Charts
import SwiftUI

extension TraceRole {
    /// Okabe–Ito colours (colour-blind safe); each role also has its own dash pattern.
    var color: Color {
        switch self {
        case .measurement: return Color(red: 0.00, green: 0.45, blue: 0.70)   // blue
        case .target: return Color(red: 0.90, green: 0.62, blue: 0.00)        // orange
        case .predicted: return Color(red: 0.00, green: 0.62, blue: 0.45)     // bluish green
        case .correction: return Color(red: 0.84, green: 0.37, blue: 0.00)    // vermillion
        case .verification: return Color(red: 0.80, green: 0.47, blue: 0.65)  // reddish purple
        case .reference: return Color.secondary
        }
    }

    var stroke: StrokeStyle {
        switch self {
        case .measurement: return StrokeStyle(lineWidth: 1.4)
        case .target: return StrokeStyle(lineWidth: 1.6, dash: [6, 4])
        case .predicted: return StrokeStyle(lineWidth: 2.0)
        case .correction: return StrokeStyle(lineWidth: 1.6, dash: [2, 2])
        case .verification: return StrokeStyle(lineWidth: 1.8, dash: [8, 2, 2, 2])
        case .reference: return StrokeStyle(lineWidth: 1, dash: [1, 3])
        }
    }
}

/// Log-frequency response plot (20 Hz–20 kHz) with several traces, optional usable-range shading
/// and a legend. Colours are paired with dash patterns so traces are distinguishable in both
/// appearances and without colour vision.
public struct ResponsePlotView: View {
    public let model: PlotModel
    public var compact: Bool
    public var showLegend: Bool

    public init(model: PlotModel, compact: Bool = false, showLegend: Bool = true) {
        self.model = model; self.compact = compact; self.showLegend = showLegend
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            chart
            if showLegend { legend }
            if showLegend && !model.regions.isEmpty { regionCaptions }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    private var chart: some View {
        Chart {
            if let r = model.usableRange, model.shadeUntrusted {
                ForEach(untrustedSpans(r), id: \.lowerBound) { span in
                    RectangleMark(xStart: .value("From", span.lowerBound), xEnd: .value("To", span.upperBound),
                                  yStart: .value("Low", model.dbRange.lowerBound), yEnd: .value("High", model.dbRange.upperBound))
                        .foregroundStyle(Color.secondary.opacity(0.18))
                }
            } else if let r = model.usableRange {
                RectangleMark(xStart: .value("From", r.lowerBound), xEnd: .value("To", r.upperBound),
                              yStart: .value("Low", model.dbRange.lowerBound), yEnd: .value("High", model.dbRange.upperBound))
                    .foregroundStyle(Color.green.opacity(0.08))
            }
            ForEach(model.regions) { region in
                RectangleMark(xStart: .value("From", max(region.lowHz, PlotModel.frequencyDomain.lowerBound)),
                              xEnd: .value("To", min(region.highHz, PlotModel.frequencyDomain.upperBound)),
                              yStart: .value("Low", model.dbRange.lowerBound), yEnd: .value("High", model.dbRange.upperBound))
                    .foregroundStyle(Self.regionColor.opacity(0.16))
            }
            ForEach(model.traces) { trace in
                ForEach(trace.points) { p in
                    LineMark(x: .value("Frequency", p.frequency),
                             y: .value("Level", min(max(p.db, model.dbRange.lowerBound), model.dbRange.upperBound)),
                             series: .value("Trace", trace.label))
                        .foregroundStyle(trace.role.color)
                        .lineStyle(trace.role.stroke)
                        .interpolationMethod(.linear)
                }
            }
        }
        .chartXScale(domain: PlotModel.frequencyDomain, type: .log)
        .chartYScale(domain: model.dbRange)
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

    private var legend: some View {
        HStack(spacing: 12) {
            ForEach(model.traces) { t in
                HStack(spacing: 4) {
                    Path { p in p.move(to: CGPoint(x: 0, y: 5)); p.addLine(to: CGPoint(x: 18, y: 5)) }
                        .stroke(t.role.color, style: t.role.stroke)
                        .frame(width: 18, height: 10)
                    Text(t.label).font(.caption2).foregroundStyle(.secondary)
                }
            }
            if model.usableRange != nil {
                HStack(spacing: 4) {
                    if model.shadeUntrusted {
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

    /// One line per region left alone, with the swatch used on the chart.
    private var regionCaptions: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(model.regions) { r in
                HStack(spacing: 4) {
                    Rectangle().fill(Self.regionColor.opacity(0.35)).frame(width: 12, height: 8)
                    Text("Left alone — \(r.caption)").font(.caption2).foregroundStyle(.secondary)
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

    private var accessibilitySummary: String {
        let names = model.traces.map(\.label).joined(separator: ", ")
        var s = "Frequency response plot with \(names)."
        if let r = model.usableRange { s += " Trusted range \(Fmt.range(r))." }
        for r in model.regions { s += " Left alone by design: \(r.caption)." }
        return s
    }
}
